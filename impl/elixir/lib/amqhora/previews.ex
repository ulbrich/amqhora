defmodule Amqhora.Preview do
  @moduledoc """
  A preview image of a node that file managers and apps can show without
  opening the app; the root's previews stand for the container. `max_px` is
  the longest side in pixels, as the app said; `media_type` is
  `image/png`, `image/jpeg` or `image/webp`. `sealed` previews (those of a
  file with sealed content) are stored encrypted. `created_at` is Unix
  milliseconds.
  """
  defstruct [:node, :max_px, :media_type, :image, :created_at, sealed: false]

  @type t :: %__MODULE__{}
end

defmodule Amqhora.Previews do
  @moduledoc """
  Previews of nodes and of the container (SPECIFICATION 2.9). The library
  never decodes images: it recognises PNG, JPEG and WebP by their magic
  numbers. Previews are not part of the trash or of a file's versions: a
  node in the trash or a read-only file can get them too. A file with
  sealed content gets sealed previews, which needs the container unlocked.
  """

  use Amqhora.Bang, except: [:max_px, :min_px, :media_type]

  import Amqhora.State, only: [ensure!: 3]

  alias Amqhora.{Container, DB, ID, Keys, Preview, Sealing, State, Tree}

  @min_px 16
  @max_px 4096

  @doc "The smallest longest side of a preview, in pixels."
  def min_px, do: @min_px
  @doc "The largest longest side of a preview, in pixels."
  def max_px, do: @max_px

  @doc "The media type of an image from its magic number, or nil if it is no PNG, JPEG or WebP."
  @spec media_type(binary()) :: String.t() | nil
  def media_type(<<0x89, "PNG\r\n", 0x1A, "\n", _::binary>>), do: "image/png"
  def media_type(<<0xFF, 0xD8, 0xFF, _::binary>>), do: "image/jpeg"
  def media_type(<<"RIFF", _::binary-4, "WEBP", _::binary>>), do: "image/webp"
  def media_type(_), do: nil

  @doc """
  Stores an image of a node whose longest side is `max_px` pixels (16 to
  4,096), replacing the one of that size; `:invalid_preview` for another
  size or an image that is no PNG, JPEG or WebP.
  """
  @spec set(Container.t(), ID.t(), binary(), pos_integer()) :: :ok | {:error, Exception.t()}
  def set(c, node, image, max_px), do: Amqhora.ok(Container.run(c, &set_preview(&1, node, image, max_px)))

  @doc "`set/4` for the container: the root's preview."
  def set_container(c, image, max_px), do: set(c, ID.root(), image, max_px)

  @doc """
  Makes a node's previews the container's: the root's previews become
  copies of them (none, if the node has none); `:is_root` for the root.
  """
  @spec use_as_container(Container.t(), ID.t()) :: :ok | {:error, Exception.t()}
  def use_as_container(c, node), do: Amqhora.ok(Container.run(c, &use_as_container_preview(&1, node)))

  @doc """
  The preview of a node to show at `min_px` pixels: the smallest one at
  least that large, else the largest there is; nil if the node has none.
  """
  @spec get(Container.t(), ID.t(), pos_integer()) :: Amqhora.result(Preview.t() | nil)
  def get(c, node, min_px) do
    with {:ok, all} <- all(c, node) do
      {:ok, Enum.find(all, &(&1.max_px >= min_px)) || List.last(all)}
    end
  end

  @doc "`get/3` for the container: the root's preview."
  def container(c, min_px), do: get(c, ID.root(), min_px)

  @doc "The previews of a node, smallest first; sealed ones need the container unlocked (`:locked`)."
  @spec all(Container.t(), ID.t()) :: Amqhora.result([Preview.t()])
  def all(c, node) do
    Container.run(c, fn st ->
      State.read(st, fn ->
        Tree.existing!(st, node)
        for p <- rows(st, node), do: %{p | image: image!(p)}
      end)
    end)
  end

  @doc "Removes every preview of a node."
  @spec remove(Container.t(), ID.t()) :: :ok | {:error, Exception.t()}
  def remove(c, node) do
    Container.run(c, fn st ->
      State.write(st, fn ->
        Tree.existing!(st, node)
        DB.run!(st.conn, "DELETE FROM previews WHERE node_id = ?", [{:blob, node}])
      end)
    end)
    |> Amqhora.ok()
  end

  # --- the operations ---

  # Order: SPECIFICATION 3.3, set_preview.
  defp set_preview(st, node, image, max_px) do
    State.write(st, fn ->
      now = State.now(st)
      Tree.existing!(st, node)

      ensure!(
        is_integer(max_px) and max_px in @min_px..@max_px,
        :invalid_preview,
        "a preview has #{@min_px} to #{@max_px} pixels"
      )

      media_type = media_type(image)
      ensure!(media_type != nil, :invalid_preview, "a preview is a PNG, JPEG or WebP image")

      sealed =
        DB.flag!(
          st.conn,
          "SELECT EXISTS (SELECT 1 FROM versions v JOIN blobs b ON b.hash = v.blob_hash " <>
            "WHERE v.node_id = ? AND b.encryption IS NOT NULL)",
          [{:blob, node}]
        )

      if sealed, do: State.require_key!(st)

      same =
        Enum.reduce(rows(st, node), false, fn p, same ->
          if p.max_px == max_px and p.sealed == sealed, do: image!(p) == image, else: same
        end)

      unless same, do: insert!(st, node, max_px, media_type, image, sealed, now)
      :ok
    end)
  end

  # Order: SPECIFICATION 3.3, use_as_container_preview.
  defp use_as_container_preview(st, node) do
    State.write(st, fn ->
      now = State.now(st)
      n = Tree.existing!(st, node)
      ensure!(not Amqhora.Node.root?(n), :is_root, "the root's previews are the container's already")
      theirs = rows(st, node)
      if Enum.any?(theirs, & &1.sealed), do: State.require_key!(st)
      ours = rows(st, ID.root())

      unless same?(theirs, ours) do
        theirs = for p <- theirs, do: %{p | image: image!(p)}
        DB.run!(st.conn, "DELETE FROM previews WHERE node_id = ?", [{:blob, ID.root()}])
        for p <- theirs, do: insert!(st, ID.root(), p.max_px, p.media_type, p.image, p.sealed, now)
      end

      :ok
    end)
  end

  # whether two nodes' previews have the same images at the same sizes,
  # sealed alike; both are sorted by size
  defp same?(a, b) do
    length(a) == length(b) and
      Enum.zip(a, b)
      |> Enum.all?(fn {x, y} -> x.max_px == y.max_px and x.sealed == y.sealed and image!(x) == image!(y) end)
  end

  # --- helpers ---

  # a node's previews as stored, sealed images sealed, by size
  defp rows(st, node) do
    st.conn
    |> DB.all!(
      "SELECT max_px, media_type, encryption, data, created_at FROM previews WHERE node_id = ? ORDER BY max_px",
      [{:blob, node}]
    )
    |> Enum.map(fn [max_px, media_type, encryption, data, created] ->
      State.stored_text!(media_type)
      Amqhora.Domain.preview!(max_px, media_type, encryption)

      %Preview{
        node: node,
        max_px: max_px,
        media_type: media_type,
        image: data,
        created_at: created,
        sealed: encryption != nil
      }
    end)
  end

  defp image!(%Preview{} = p), do: Sealing.preview_image!(p.node, p.max_px, p.image, p.sealed)

  defp insert!(st, node, max_px, media_type, image, sealed, now) do
    {data, encryption} =
      if sealed,
        do: {Keys.seal(st, Sealing.preview_context(node, max_px), image), Sealing.encryption()},
        else: {image, nil}

    DB.run!(
      st.conn,
      "INSERT OR REPLACE INTO previews (node_id, max_px, media_type, encryption, data, created_at) VALUES (?, ?, ?, ?, ?, ?)",
      [{:blob, node}, max_px, media_type, encryption, {:blob, data}, now]
    )
  end
end
