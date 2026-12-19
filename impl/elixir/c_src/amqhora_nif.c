/*
 * The native part of the Elixir library: Argon2id (RFC 9106, version 0x13)
 * with the reference implementation in c_src/argon2 (CC0 1.0 or Apache 2.0).
 * Erlang's :crypto has no Argon2id, and Argon2id in Elixir would take seconds
 * for the default cost of 64 MiB and 3 passes. The NIF runs on a dirty CPU
 * scheduler, so a derivation never blocks the ordinary schedulers. Nothing
 * else is native: SQLite is exqlite's, the rest of the cryptography Erlang's.
 */

#include <string.h>

#include "erl_nif.h"
#include "argon2.h"

/* argon2id(password, salt, memory_kib, passes, length) ->
 * {:ok, binary} | {:error, message}; one lane, as the format uses */
static ERL_NIF_TERM argon2id_nif(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
  ErlNifBinary password, salt, out;
  unsigned int memory_kib, passes, length;
  (void)argc;
  if (!enif_inspect_binary(env, argv[0], &password) || !enif_inspect_binary(env, argv[1], &salt) ||
      !enif_get_uint(env, argv[2], &memory_kib) || !enif_get_uint(env, argv[3], &passes) ||
      !enif_get_uint(env, argv[4], &length)) {
    return enif_make_badarg(env);
  }
  if (!enif_alloc_binary(length, &out)) {
    return enif_make_tuple2(env, enif_make_atom(env, "error"), enif_make_string(env, "out of memory", ERL_NIF_LATIN1));
  }
  int rc = argon2id_hash_raw(passes, memory_kib, 1, password.data, password.size, salt.data, salt.size, out.data,
                             out.size);
  if (rc != ARGON2_OK) {
    enif_release_binary(&out);
    return enif_make_tuple2(env, enif_make_atom(env, "error"),
                            enif_make_string(env, argon2_error_message(rc), ERL_NIF_LATIN1));
  }
  return enif_make_tuple2(env, enif_make_atom(env, "ok"), enif_make_binary(env, &out));
}

static ErlNifFunc functions[] = {
    {"argon2id_nif", 5, argon2id_nif, ERL_NIF_DIRTY_JOB_CPU_BOUND},
};

ERL_NIF_INIT(Elixir.Amqhora.Native, functions, NULL, NULL, NULL, NULL)
