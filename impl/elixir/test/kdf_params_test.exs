defmodule Amqhora.KdfParamsTest do
  # encryption_keys.kdf_params as read from an untrusted file (R10): the
  # library's own JSON parser reads them as Go's encoding/json does. The
  # expected results are Go's parseArgon2Params on the same texts; "@" stands
  # for the four valid members.
  use ExUnit.Case, async: true

  alias Amqhora.KdfParams

  @members ~s("salt":"00112233445566778899aabbccddeeff","memory_kib":8,"passes":1,"lanes":1)

  test "parses as Go's encoding/json does" do
    for {text, want} <- [
          {"{@}", {8, 1}},
          {"{\"salt\":\"0011223344556677889\\u0039aabbccddeeff\",\"memory_kib\":8,\"passes\":1,\"lanes\":1}", {8, 1}},
          {"{\"salt\":\"00112233445566778899AABBCCDDEEFF\",\"memory_kib\":8,\"passes\":1,\"lanes\":1}", {8, 1}},
          {"{\"salt\":\"0011\",\"memory_kib\":8,\"passes\":1,\"lanes\":1}", :error},
          {"{\"salt\":null,\"memory_kib\":8,\"passes\":1,\"lanes\":1}", :error},
          {"{\"salt\":1,\"memory_kib\":8,\"passes\":1,\"lanes\":1}", :error},
          {"{\"salt\":\"00112233445566778899aabbccddeeff\",\"memory_kib\":8.0,\"passes\":1,\"lanes\":1}", :error},
          {"{\"salt\":\"00112233445566778899aabbccddeeff\",\"memory_kib\":8e0,\"passes\":1,\"lanes\":1}", :error},
          {"{\"salt\":\"00112233445566778899aabbccddeeff\",\"memory_kib\":\"8\",\"passes\":1,\"lanes\":1}", :error},
          {"{\"salt\":\"00112233445566778899aabbccddeeff\",\"memory_kib\":-8,\"passes\":1,\"lanes\":1}", :error},
          {"{\"salt\":\"00112233445566778899aabbccddeeff\",\"memory_kib\":7,\"passes\":1,\"lanes\":1}", :error},
          {"{\"salt\":\"00112233445566778899aabbccddeeff\",\"memory_kib\":1048576,\"passes\":1,\"lanes\":1}",
           {1_048_576, 1}},
          {"{\"salt\":\"00112233445566778899aabbccddeeff\",\"memory_kib\":1048577,\"passes\":1,\"lanes\":1}", :error},
          {"{\"salt\":\"00112233445566778899aabbccddeeff\",\"memory_kib\":99999999999999999999,\"passes\":1,\"lanes\":1}",
           :error},
          {"{\"salt\":\"00112233445566778899aabbccddeeff\",\"memory_kib\":8,\"passes\":0,\"lanes\":1}", :error},
          {"{\"salt\":\"00112233445566778899aabbccddeeff\",\"memory_kib\":8,\"passes\":16,\"lanes\":1}", {8, 16}},
          {"{\"salt\":\"00112233445566778899aabbccddeeff\",\"memory_kib\":8,\"passes\":17,\"lanes\":1}", :error},
          {"{\"salt\":\"00112233445566778899aabbccddeeff\",\"memory_kib\":8,\"passes\":1,\"lanes\":2}", :error},
          {"{\"salt\":\"00112233445566778899aabbccddeeff\",\"memory_kib\":8,\"passes\":1,\"lanes\":true}", :error},
          {"{\"salt\":\"00112233445566778899aabbccddeeff\",\"memory_kib\":8,\"passes\":1,\"lanes\":null}", :error},
          {"{@,\"x\":\"\\ud800\"}", {8, 1}},
          {"{@,\"x\":\"\\udc00\\ud800x\"}", {8, 1}},
          {"{@,\"x\":\"\\ud83d\\ude00\"}", {8, 1}},
          {"{@,\"x\":[1,2,{\"a\":[]}]}", {8, 1}},
          {"{@,\"x\":{}}", {8, 1}},
          {"{@,\"x\":true}", {8, 1}},
          {"{@,\"x\":false}", {8, 1}},
          {"{@,\"x\":null}", {8, 1}},
          {"{@,\"x\":\"\\b\\f\\n\\r\\t\\/\\\\\\\"\"}", {8, 1}},
          {"{@,\"x\":\"\\x\"}", :error},
          {"{@,\"x\":\"\\u12\"}", :error},
          {"{@,\"x\":\"\\uZZZZ\"}", :error},
          {"{@,\"x\":\"\x01\"}", :error},
          {"{@,\"x\":1.5e-3}", {8, 1}},
          {"{@,\"x\":-0}", {8, 1}},
          {"{@,\"x\":01}", :error},
          {"{@,\"x\":.5}", :error},
          {"{@,\"x\":1.}", :error},
          {"{@,\"x\":-}", :error},
          {"{@} ", {8, 1}},
          {" {@}", {8, 1}},
          {"{@}x", :error},
          {"{@}{}", :error},
          {"{\"salt\":\"00112233445566778899aabbccddeeff\",\"salt\":\"00\",\"memory_kib\":8,\"passes\":1,\"lanes\":1}",
           :error},
          {"{\"salt\":\"00\",@}", {8, 1}},
          {"{}", :error},
          {"[]", :error},
          {"null", :error},
          {"", :error},
          {"{", :error},
          {"{\"a\"}", :error},
          {"{\"a\":}", :error},
          {"{\"a\":1,}", :error},
          {"{,\"a\":1}", :error},
          {"{\"a\":1 \"b\":2}", :error},
          {"{\"Salt\":\"00112233445566778899aabbccddeeff\",\"memory_kib\":8,\"passes\":1,\"lanes\":1}", :error},
          {"{@,\"x\":\"\\ud800\\u0041\"}", {8, 1}},
          {"{@,\"x\":\"\\ud800\\ud800\"}", {8, 1}},
          {"{@,\"x\":[]}", {8, 1}},
          {"{@,\"x\":[1,]}", :error},
          {"{@,\"x\":[1 2]}", :error},
          {"{@,\"x\":tru}", :error},
          {"{@,\"x\":nul}", :error},
          {"\t\n\r{@}", {8, 1}},
          {"{\"salt\" : \"00112233445566778899aabbccddeeff\",\"memory_kib\" : 8,\"passes\" : 1,\"lanes\" : 1}", {8, 1}},
          {"{\"salt\":\"00112233445566778899aabbccddeeff\",\"memory_kib\":8 ,\"passes\":1,\"lanes\":1}", {8, 1}},
          {"{@,\"x\":\"é\"}", {8, 1}}
        ] do
      text = String.replace(text, "@", @members)

      got =
        case KdfParams.parse(text) do
          {:ok, <<0x00112233445566778899AABBCCDDEEFF::128>>, memory, passes} -> {memory, passes}
          other -> other
        end

      assert got == want, inspect(text)
    end
  end

  test "is damaged when not text or not UTF-8" do
    assert KdfParams.parse(nil) == :error
    assert KdfParams.parse(5) == :error
    assert KdfParams.parse("{" <> @members <> ~s(,"x":"\xFF"})) == :error
  end

  test "writes what it reads" do
    salt = :binary.copy(<<7>>, 16)
    assert KdfParams.parse(KdfParams.encode(salt, 1024, 3)) == {:ok, salt, 1024, 3}
  end
end
