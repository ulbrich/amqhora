.PHONY: help setup doctor check test schema-sync schema-check schema-lock spec spec-axioms conformance conformance-check conformance-cross dart-get dart-analyze dart-test go-vet go-test rust-lint rust-test cli-lint cli-test cli-build cli-install cli-uninstall amqhorad-lint amqhorad-test amqhorad-build amqhorad-install amqhorad-uninstall amqhorad-litmus kotlin-lint kotlin-test blood-get blood-lint blood-test example-get example-analyze example-test example-container bench-build bench coverage clean

default: help

help:
	@echo "Amqhora"
	@perl -nle'print $& if m{^[a-zA-Z0-9_-]+:.*?## .*$$}' $(MAKEFILE_LIST) | sort | awk 'BEGIN {FS = ":.*?## "}; {printf "\033[36m%-30s\033[0m %s\n", $$1, $$2}'

setup: ## Install the pinned toolchains: Dart, Go, Flutter, Erlang, Elixir and Node.js via asdf (.tool-versions), Lean via elan (spec/lean-toolchain); Rust via rustup (rust-toolchain.toml) with LLVM's tools and cargo-llvm-cov (make coverage); Blood's compiler (impl/blood/workspace.blood) with Clang 16 and SQLite's source; checks for a JDK 21 (Kotlin) and libsodium
	@command -v asdf >/dev/null 2>&1 || { echo "asdf is missing: https://asdf-vm.com/guide/getting-started.html"; exit 1; }
	asdf plugin add dart >/dev/null 2>&1 || true
	asdf install dart
	asdf plugin add golang >/dev/null 2>&1 || true
	asdf install golang
	asdf plugin add flutter >/dev/null 2>&1 || true
	asdf install flutter
	asdf plugin add nodejs >/dev/null 2>&1 || true
	asdf install nodejs
	@# asdf builds Erlang from source (kerl): needs a C compiler and OpenSSL, not Java, wxWidgets or ODBC
	asdf plugin add erlang >/dev/null 2>&1 || true
	KERL_CONFIGURE_OPTIONS="$${KERL_CONFIGURE_OPTIONS:---without-javac --without-wx --without-odbc}" asdf install erlang
	asdf plugin add elixir >/dev/null 2>&1 || true
	asdf install elixir
	mix local.hex --force --if-missing && mix local.rebar --force --if-missing
	@if ! command -v elan >/dev/null 2>&1 && command -v brew >/dev/null 2>&1; then \
	  echo "Installing elan (the Lean version manager) with Homebrew"; \
	  brew install elan-init; \
	fi
	@command -v elan >/dev/null 2>&1 || { echo "\nelan (the Lean version manager) is missing. Install it from\n  https://github.com/leanprover/elan\nthen run 'make setup' again."; exit 1; }
	elan toolchain install `cat spec/lean-toolchain`
	@if command -v rustup >/dev/null 2>&1; then \
	  rustup toolchain install; \
	  rustup component add llvm-tools-preview; \
	  cargo llvm-cov --version >/dev/null 2>&1 || cargo install cargo-llvm-cov --locked; \
	elif command -v cargo >/dev/null 2>&1; then \
	  echo "\ncargo is not managed by rustup, so the version pinned in rust-toolchain.toml is not used.\nimpl/rust needs Rust 1.88 or newer; install rustup from https://rustup.rs"; \
	else \
	  echo "\nRust is missing, needed for impl/rust. Install it with rustup: https://rustup.rs"; \
	fi
	@command -v java >/dev/null 2>&1 || echo "\nA JDK 21 is missing, needed for impl/kotlin (Gradle comes with ./gradlew). Install one, e.g. from https://adoptium.net"
	@if pkg-config --exists libsodium 2>/dev/null || ls /opt/homebrew/lib/libsodium.* /usr/local/lib/libsodium.* /usr/lib/*/libsodium.* >/dev/null 2>&1; then \
	  echo "libsodium found"; \
	elif command -v brew >/dev/null 2>&1; then \
	  echo "Installing libsodium with Homebrew"; \
	  brew install libsodium; \
	else \
	  echo "\nlibsodium is missing (needed by the Dart tests for encryption). Install it with your package manager,\ne.g. 'apt install libsodium-dev', or from https://doc.libsodium.org/installation"; \
	fi
	@# Blood: its installer puts the pinned compiler into ~/.blood and changes no shell profile
	@if [ -x "$(BLOOD)" ]; then \
	  BLOOD_TOOLCHAIN_AUTO=1 "$(BLOOD)" toolchain install $(BLOOD_PIN); \
	elif command -v curl >/dev/null 2>&1; then \
	  echo "Installing Blood $(BLOOD_PIN) into ~/.blood (https://blood-lang.org/install.sh)"; \
	  curl -fsSL https://blood-lang.org/install.sh | sh -s -- --version $(BLOOD_PIN) \
	    || echo "\nInstalling Blood failed; it needs macOS 15 or later on arm64, Linux x86-64-v3 or Linux arm64."; \
	else \
	  echo "\nBlood is missing, needed for impl/blood, and curl to install it. Install Blood with\n  curl -fsSL https://blood-lang.org/install.sh | sh -s -- --version $(BLOOD_PIN)"; \
	fi
	@cc="$${BLOOD_CC:-clang}"; \
	v=`$$cc --version 2>/dev/null | sed -n 's/.*clang version \([0-9][0-9]*\).*/\1/p' | head -1`; \
	if [ -n "$$v" ] && [ "$$v" -ge 16 ]; then \
	  echo "Clang $$v found (Blood compiles through it)"; \
	elif command -v brew >/dev/null 2>&1; then \
	  echo "Installing Clang with Homebrew (llvm), for Blood"; \
	  brew install llvm; \
	  echo "\nLet Blood use it: export BLOOD_CC=`brew --prefix llvm`/bin/clang"; \
	else \
	  echo "\nClang 16 or later is missing, needed by Blood for impl/blood. Install it with your package manager,\ne.g. 'apt install clang', and set BLOOD_CC when it is not the clang on the PATH."; \
	fi
	@if command -v curl >/dev/null 2>&1 && command -v unzip >/dev/null 2>&1; then \
	  impl/blood/fetch-sqlite.sh; \
	else \
	  echo "\ncurl and unzip are missing, needed to fetch SQLite for impl/blood (impl/blood/fetch-sqlite.sh)."; \
	fi
	@echo "\nSetup done. Check the versions with:\n\n> make doctor\n"

doctor: ## Show the versions of all tools this repository uses
	@printf "%-10s %s\n" asdf "`asdf --version 2>/dev/null || echo missing`"
	@printf "%-10s %s\n" dart "`command -v dart >/dev/null 2>&1 && dart --version 2>&1 | head -1 || echo missing`"
	@printf "%-10s %s\n" go "`command -v go >/dev/null 2>&1 && go version || echo missing`"
	@printf "%-10s %s\n" flutter "`command -v flutter >/dev/null 2>&1 && flutter --version 2>/dev/null | head -1 || echo missing`"
	@printf "%-10s %s\n" node "`node --version 2>/dev/null || echo missing`"
	@printf "%-10s %s\n" erlang "`erl -noshell -eval 'io:format(\"OTP ~s~n\", [erlang:system_info(otp_release)]), halt().' 2>/dev/null || echo missing`"
	@printf "%-10s %s\n" elixir "`elixir --version 2>/dev/null | tail -1 || echo missing`"
	@printf "%-10s %s\n" cargo "`cargo --version 2>/dev/null || echo missing`"
	@printf "%-10s %s\n" llvm-cov "`cargo llvm-cov --version 2>/dev/null || echo 'missing (make coverage): cargo install cargo-llvm-cov'`"
	@printf "%-10s %s\n" llvm-tools "`rustup component list --installed 2>/dev/null | grep '^llvm-tools' || echo 'missing (make coverage): rustup component add llvm-tools-preview'`"
	@printf "%-10s %s\n" java "`command -v java >/dev/null 2>&1 && java -version 2>&1 | grep -v JAVA_TOOL_OPTIONS | head -1 || echo missing` (impl/kotlin needs 21)"
	@printf "%-10s %s\n" blood "`\"$(BLOOD)\" --version 2>/dev/null | head -1 || echo missing`"
	@printf "%-10s %s\n" clang "`$${BLOOD_CC:-clang} --version 2>/dev/null | head -1 || echo missing` (impl/blood needs 16 or later)"
	@printf "%-10s %s\n" elan "`elan --version 2>/dev/null || echo missing`"
	@printf "%-10s %s\n" lean "`cd spec && lean --version 2>/dev/null || echo missing`"
	@printf "%-10s %s\n" libsodium "`pkg-config --modversion libsodium 2>/dev/null || echo 'not found by pkg-config'`"
	@printf "%-10s %s (pinned: %s)\n" "lean pin" "`cat spec/lean-toolchain`" "spec/lean-toolchain"
	@printf "%-10s %s (pinned: %s)\n" "dart pin" "`sed -n 's/^dart //p' .tool-versions`" ".tool-versions"
	@printf "%-10s %s (pinned: %s)\n" "go pin" "`sed -n 's/^golang //p' .tool-versions`" ".tool-versions"
	@printf "%-10s %s (pinned: %s)\n" "flutter pin" "`sed -n 's/^flutter //p' .tool-versions`" ".tool-versions"
	@printf "%-10s %s (pinned: %s)\n" "node pin" "`sed -n 's/^nodejs //p' .tool-versions`" ".tool-versions"
	@printf "%-10s %s (pinned: %s)\n" "erlang pin" "`sed -n 's/^erlang //p' .tool-versions`" ".tool-versions"
	@printf "%-10s %s (pinned: %s)\n" "elixir pin" "`sed -n 's/^elixir //p' .tool-versions`" ".tool-versions"
	@printf "%-10s %s (pinned: %s)\n" "blood pin" "$(BLOOD_PIN)" "impl/blood/workspace.blood"
	@# Blood is pre-alpha and releases often; a newer release only matters once the pin moves to it
	@latest=`curl -fsSLI --connect-timeout 5 --max-time 10 -o /dev/null -w '%{url_effective}' \
	  https://github.com/anomalyco/blood/releases/latest 2>/dev/null | sed -n 's|.*/releases/tag/v\{0,1\}||p'`; \
	if [ -z "$$latest" ]; then s="unknown: github.com not reachable"; \
	elif [ "$$latest" = "$(BLOOD_PIN)" ]; then s="$$latest, the pinned version"; \
	else s="$$latest released, $(BLOOD_PIN) pinned: to update, run 'blood toolchain use $$latest' in impl/blood, then make blood-lint blood-test conformance-cross"; fi; \
	printf "%-10s %s\n" "blood new" "$$s"
	@printf "%-10s %s (pinned: %s)\n" "rust pin" "`sed -n 's/^channel = \"\(.*\)\"/\1/p' rust-toolchain.toml`" "rust-toolchain.toml"

check: schema-check spec spec-axioms conformance-check dart-analyze dart-test go-vet go-test rust-lint rust-test cli-lint cli-test amqhorad-lint amqhorad-test kotlin-lint kotlin-test elixir-lint elixir-test typescript-lint typescript-test blood-lint blood-test conformance-cross example-analyze example-test ## Everything CI checks: schema copies, proofs, generated tests, Dart, Go, Rust, Kotlin, Elixir, TypeScript, Blood, the command line, the server and the example app

test: check

schema-sync: ## Copy schema/amqhora-1.sql into SPECIFICATION.md and the implementations
	scripts/schema-sync.sh

schema-check: ## Fail if a copy of the schema differs from schema/amqhora-1.sql, or the schema changed but the format version did not (schema/format.lock)
	scripts/schema-sync.sh --check
	scripts/schema-lock.sh --check

schema-lock: ## Record the format version and the hash of the normalised schema in schema/format.lock (after bumping the version)
	scripts/schema-lock.sh

spec: ## Build the Lean specification and check all proofs
	cd spec && lake build

spec-axioms: spec ## Show the axioms the main theorems rely on (fails on 'sorry')
	@cd spec && printf 'import Amqhora\n#print axioms Amqhora.tombstones_grow\n#print axioms Amqhora.hard_deleted_never_return\n#print axioms Amqhora.ids_stay_unique\n#print axioms Amqhora.non_deletable_survives\n#print axioms Amqhora.softDelete_needs_deletable_subtree\n#print axioms Amqhora.versions_kept\n#print axioms Amqhora.content_frozen\n#print axioms Amqhora.reachable_nodeIdsUnique\n#print axioms Amqhora.reachable_noTombstonedNodes\n#print axioms Amqhora.reachable_non_deletable_survives\n#print axioms Amqhora.op_treeInv\n#print axioms Amqhora.reachable_tree_wellFormed\n#print axioms Amqhora.op_versionInv\n#print axioms Amqhora.reachable_versions_wellFormed\n#print axioms Amqhora.sealNode_keeps_plain\n#print axioms Amqhora.rekey_keeps_plain\n#print axioms Amqhora.reachable_validChunkSize\n#print axioms Amqhora.op_shapeInv\n#print axioms Amqhora.op_flagsInv\n#print axioms Amqhora.reachable_parents_wellFormed\n#print axioms Amqhora.op_blobInv\n#print axioms Amqhora.reachable_blobs_wellFormed\n#print axioms Amqhora.op_depthInv\n#print axioms Amqhora.reachable_depthValid\n#print axioms Amqhora.op_previewInv\n#print axioms Amqhora.reachable_previewsValid\n#print axioms Amqhora.op_sigInv\n#print axioms Amqhora.reachable_signatures\n#print axioms Amqhora.op_encInv\n#print axioms Amqhora.reachable_encryption\n#print axioms Amqhora.op_dataKeyInv\n#print axioms Amqhora.reachable_dataKey\n#print axioms Amqhora.nextVersion_fresh\n#print axioms Amqhora.op_vstrInv\n#print axioms Amqhora.reachable_versionStrings_unique\n#print axioms Amqhora.op_vformInv\n#print axioms Amqhora.reachable_versionStrings_wellFormed\n#print axioms Amqhora.runChecks_error_iff\n#print axioms Amqhora.Op.apply_error_iff\n#print axioms Amqhora.Op.frame\n#print axioms Amqhora.reachable_allInv\n#print axioms Amqhora.Frame.eq\n#print axioms Amqhora.version_content_passes\n#print axioms Amqhora.container_encrypted_passes\n#print axioms Amqhora.create_nameFree_depth_passes\n#print axioms Amqhora.op_buriedInv\n#print axioms Amqhora.idUsed_not_buried\n#print axioms Amqhora.newId_unused_buried_passes\n#print axioms Amqhora.nodeChecks_exists_passes\n#print axioms Amqhora.folderChecks_exists_passes\n#print axioms Amqhora.fileCheck_exists_passes\n#print axioms Amqhora.softDelete_root_passes\n#print axioms Amqhora.createFileWithContent_newId_passes\n#print axioms Amqhora.createFileWithContent_write_passes\n#print axioms Amqhora.PairKind.never_both\n#print axioms Amqhora.Op.pairs_infix\n#print axioms Amqhora.readContent.pairs_infix\n#print axioms Amqhora.Op.mem_names\n#print axioms Amqhora.Op.names_nodup\n' > .lake/Axioms.lean && \
	  out=`lake env lean .lake/Axioms.lean` && echo "$$out" && ! echo "$$out" | grep -q sorryAx

conformance: spec ## Regenerate the conformance tests in conformance/ and the check-order table of SPECIFICATION.md from the specification
	cd spec && lake exe vectors ../conformance --spec ../SPECIFICATION.md

conformance-check: spec ## Fail if conformance/ is not what the specification generates
	@tmp=`mktemp -d` && cp SPECIFICATION.md $$tmp/SPECIFICATION.md && \
	  (cd spec && lake exe vectors $$tmp --spec $$tmp/SPECIFICATION.md >/dev/null) && \
	  for f in $$tmp/*.json; do cmp -s $$f conformance/`basename $$f` || { echo "conformance/`basename $$f` is outdated (run 'make conformance')"; rm -rf $$tmp; exit 1; }; done; \
	  cmp -s $$tmp/SPECIFICATION.md SPECIFICATION.md || { echo "the check order in SPECIFICATION.md is outdated (run 'make conformance')"; rm -rf $$tmp; exit 1; }; \
	  rm -rf $$tmp; echo "conformance/ and the check order in SPECIFICATION.md match the specification"

conformance-cross: dart-get blood-get ## Run every implementation's conformance tests and compare the bytes they store (salts, nonces, ciphertexts) across all seven
	BLOOD="$(BLOOD)" sh scripts/conformance-cross.sh

dart-get: ## Fetch the Dart package's dependencies (flutter pub get, else dart pub get without the example app)
	cd impl/dart && { command -v flutter >/dev/null 2>&1 && flutter pub get; } || dart pub get --no-example

dart-analyze: dart-get ## Analyze the Dart package
	cd impl/dart && dart analyze --fatal-infos

dart-test: dart-get ## Run the Dart tests, including all conformance tests
	cd impl/dart && dart test --reporter=failures-only

go-vet: ## Check the Go module's formatting and run go vet
	@cd impl/go && out=`gofmt -l .` && { [ -z "$$out" ] || { echo "not gofmt-formatted:\n$$out"; exit 1; }; }
	cd impl/go && go vet ./...

go-test: ## Run the Go tests, including all conformance tests
	cd impl/go && go test ./...

rust-lint: ## Check the Rust crate's formatting and run clippy
	cd impl/rust && cargo fmt --check
	cd impl/rust && cargo clippy --all-targets -- -D warnings

rust-test: ## Run the Rust tests, including all conformance tests
	cd impl/rust && cargo test

# media-types/ is the media-type guess the command line shares with amqhorad;
# it builds into cli/target, so that it needs no target folder of its own
cli-lint: ## Check the formatting of the amqhora command line and of media-types/, and run clippy on both
	cd cli && cargo fmt --check
	cd cli && cargo clippy --all-targets -- -D warnings
	cd media-types && cargo fmt --check
	cd media-types && cargo clippy --all-targets --target-dir ../cli/target -- -D warnings

cli-test: ## Run the amqhora command line's tests against the built binary, and those of media-types/
	cd media-types && cargo test --target-dir ../cli/target
	cd cli && cargo test

cli-build: ## Build the amqhora command line (release) into cli/target/release/amqhora
	cd cli && cargo build --release --locked

# where cli-install and amqhorad-install put their binary: PREFIX/bin. A copy
# of the release build, not `cargo install`, which would leave its records in
# PREFIX too.
PREFIX ?= $(HOME)

cli-install: cli-build ## Install the amqhora command line into ~/bin, or PREFIX/bin with PREFIX=...
	install -d "$(PREFIX)/bin"
	install -m 755 cli/target/release/amqhora "$(PREFIX)/bin/amqhora"
	@case ":$$PATH:" in *":$(PREFIX)/bin:"*) ;; *) echo "note: $(PREFIX)/bin is not on PATH";; esac

cli-uninstall: ## Remove the amqhora command line installed by cli-install (same PREFIX)
	rm -f "$(PREFIX)/bin/amqhora"

amqhorad-lint: ## Check the amqhorad server's formatting and run clippy
	cd amqhorad && cargo fmt --check
	cd amqhorad && cargo clippy --all-targets -- -D warnings

amqhorad-test: ## Run the amqhorad server's tests: S3 through the AWS SDK, WebDAV over HTTP, the binary
	cd amqhorad && cargo test

amqhorad-build: ## Build the amqhorad server (release) into amqhorad/target/release/amqhorad
	cd amqhorad && cargo build --release --locked

amqhorad-install: amqhorad-build ## Install the amqhorad server into ~/bin, or PREFIX/bin with PREFIX=...
	install -d "$(PREFIX)/bin"
	install -m 755 amqhorad/target/release/amqhorad "$(PREFIX)/bin/amqhorad"
	@case ":$$PATH:" in *":$(PREFIX)/bin:"*) ;; *) echo "note: $(PREFIX)/bin is not on PATH";; esac

amqhorad-uninstall: ## Remove the amqhorad server installed by amqhorad-install (same PREFIX)
	rm -f "$(PREFIX)/bin/amqhorad"

amqhorad-litmus: ## Run the WebDAV test suite litmus against amqhorad and write amqhorad/litmus/results.txt (needs litmus: amqhorad/README.md); not part of check
	amqhorad/litmus/run.sh

kotlin-lint: ## Check the Kotlin library's formatting with ktlint (warnings are errors when compiling)
	cd impl/kotlin && ./gradlew --no-daemon ktlintCheck

kotlin-test: ## Run the Kotlin tests, including the conformance tests
	cd impl/kotlin && ./gradlew --no-daemon test

.PHONY: elixir-get elixir-lint elixir-test

elixir-get: ## Fetch the Elixir package's pinned dependencies (mix.lock)
	cd impl/elixir && mix deps.get

elixir-lint: elixir-get ## Check the Elixir package's formatting and compile it with warnings as errors
	cd impl/elixir && mix format --check-formatted
	cd impl/elixir && MIX_ENV=test mix compile --force --warnings-as-errors

elixir-test: elixir-get ## Run the Elixir tests, including all conformance tests
	cd impl/elixir && mix test

.PHONY: typescript-get typescript-lint typescript-test

# npm ci only when package-lock.json is newer than the last install on this
# platform: TypeScript's compiler is native, one package per platform, so an
# install made on another system (a shared checkout) does not count. npm ci
# empties node_modules first, which also removes the other platform's stamp.
TYPESCRIPT_STAMP := impl/typescript/node_modules/.installed-$(shell uname -s)-$(shell uname -m)

$(TYPESCRIPT_STAMP): impl/typescript/package-lock.json
	cd impl/typescript && npm ci --no-audit --no-fund
	touch $@

typescript-get: $(TYPESCRIPT_STAMP) ## Install the TypeScript package's pinned dependencies (npm ci)

typescript-lint: typescript-get ## Type-check the TypeScript package (tsc, strict) and check its formatting (Prettier)
	cd impl/typescript && npm run --silent lint

typescript-test: typescript-get ## Run the TypeScript tests, including all conformance tests
	cd impl/typescript && npm test --silent

.PHONY: blood-get blood-lint blood-test

# Blood's installer puts the compiler in ~/.blood/bin, which may not be on PATH.
BLOOD ?= $(shell command -v blood 2>/dev/null || echo $(HOME)/.blood/bin/blood)
# The Blood version impl/blood/workspace.blood pins
BLOOD_PIN := $(shell sed -n 's/.*toolchain: "\(.*\)".*/\1/p' impl/blood/workspace.blood)

blood-get: ## Fetch the SQLite amalgamation the Blood library compiles in (impl/blood/fetch-sqlite.sh, fixed SHA-256)
	impl/blood/fetch-sqlite.sh

blood-lint: blood-get ## Type-check the Blood library and its benchmark program, and run Blood's lints
	cd impl/blood && "$(BLOOD)" check
	cd impl/blood && "$(BLOOD)" lint

blood-test: blood-get ## Run the Blood tests, including all conformance tests
	cd impl/blood && "$(BLOOD)" test

example-get: ## Fetch the example app's dependencies (needs Flutter)
	cd impl/dart/example && flutter pub get

example-analyze: example-get ## Analyze the Flutter example app (Amqhora Browser)
	cd impl/dart/example && flutter analyze --fatal-infos

example-test: example-get ## Run the example app's tests, including the check that its bundled container is current
	cd impl/dart/example && flutter test

example-container: example-get ## Rewrite the example app's bundled container after changing lib/src/example_content.dart
	cd impl/dart/example && dart run tool/build_example_container.dart

bench-build: ## Build the benchmark programs in bench/: Dart ahead of time, Go, Rust and Blood with --release, Kotlin for the JVM, Elixir in the prod environment; TypeScript runs from its sources
	bench/run.sh --build-only

bench: ## Run the benchmark on every implementation and write bench/results.md (BENCH_SCALE, BENCH_RUNS, ...: bench/README.md); not part of check
	bench/run.sh

coverage: dart-get ## Measure the tests' line coverage of every library, the command line and the server, and list the files below COVERAGE_MIN (90) percent; reports in coverage/ (COVERAGE_STRICT=1, COVERAGE_PARTS: scripts/coverage.sh); not part of check
	scripts/coverage.sh

clean: ## Remove build outputs and caches: Lean's .lake, Dart's .dart_tool, Rust's targets, Kotlin's build and Gradle caches, the example app's build and generated Flutter files, the benchmark programs, the coverage reports, stray test containers
	rm -rf spec/.lake
	rm -rf impl/dart/.dart_tool
	rm -rf impl/rust/target cli/target amqhorad/target
	rm -rf impl/kotlin/build impl/kotlin/.gradle impl/kotlin/.kotlin
	rm -rf bench/dart/out bench/dart/.dart_tool bench/go/out bench/rust/out bench/rust/target bench/kotlin/out bench/kotlin/build bench/kotlin/.gradle bench/kotlin/.kotlin
	rm -rf bench/elixir/out bench/elixir/_build bench/elixir/deps bench/typescript/out bench/blood/out
	rm -rf coverage
	rm -rf impl/dart/example/.dart_tool impl/dart/example/build impl/dart/example/.flutter-plugins-dependencies
	rm -rf impl/dart/example/macos/Flutter/ephemeral impl/dart/example/ios/Flutter/ephemeral \
	  impl/dart/example/linux/flutter/ephemeral impl/dart/example/windows/flutter/ephemeral
	find . \( -name '*.amqhora-journal' -o -name '*.amqhora-wal' -o -name '*.amqhora-shm' \) -type f -delete
	find impl/go -name '*.amqhora' -type f -delete
