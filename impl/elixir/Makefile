# Builds the NIF of the Elixir library (c_src/amqhora_nif.c: Argon2id with
# the reference implementation in c_src/argon2). mix compile runs it through
# elixir_make, which sets ERTS_INCLUDE_DIR and MIX_APP_PATH.

ARGON2 = c_src/argon2
SRC = c_src/amqhora_nif.c $(ARGON2)/argon2.c $(ARGON2)/core.c $(ARGON2)/ref.c $(ARGON2)/encoding.c \
      $(ARGON2)/blake2/blake2b.c
HEADERS = $(wildcard $(ARGON2)/*.h $(ARGON2)/blake2/*.h)

CFLAGS ?= -O2
CFLAGS += -std=c99 -Wall -DARGON2_NO_THREADS -I"$(ERTS_INCLUDE_DIR)" -I$(ARGON2)

PRIV_DIR = $(MIX_APP_PATH)/priv
NIF = $(PRIV_DIR)/amqhora_nif.so
# the SQLite extension every connection loads (c_src/amqhora_sqlite.c),
# compiled against the headers of exqlite's SQLite (EXQLITE_SRC, from mix.exs)
EXTENSION = $(PRIV_DIR)/amqhora_sqlite.so

ifeq ($(shell uname -s),Darwin)
	LIB_FLAGS = -dynamiclib -undefined dynamic_lookup
else
	LIB_FLAGS = -shared -fPIC -fvisibility=hidden
endif

all: $(NIF) $(EXTENSION)

$(NIF): $(SRC) $(HEADERS)
	@mkdir -p $(PRIV_DIR)
	$(CC) $(CFLAGS) $(LIB_FLAGS) $(SRC) -o $@

$(EXTENSION): c_src/amqhora_sqlite.c
	@mkdir -p $(PRIV_DIR)
	$(CC) $(CFLAGS) $(LIB_FLAGS) -I"$(EXQLITE_SRC)" c_src/amqhora_sqlite.c -o $@

clean:
	rm -f $(NIF) $(EXTENSION)

.PHONY: all clean
