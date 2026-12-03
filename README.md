# mulle-search

`mulle-search` is a local, incremental full-text search database for markdown
documentation. It adds project docs (`README.md` / `dox/**/*.md` by
default, or selected subdirectories with `--docs-dir`), howto brain content,
and API documents; queries use SQLite FTS5 (textual search) plus optional
sqlite-vec KNN retrieval and embeddings from a local Ollama server.

One search database is shared by the machine. The caller decides what to add and how it
is tagged:

- `--repo <name>` makes a source visible to queries that ask for that repo.
- `--global` makes a source visible to every scoped query.
- With neither option, a source is global for backwards compatibility.

`mulle-search` deliberately does not discover projects, dependencies, or API
files. `mulle-sde search` performs that discovery and calls these primitives
with explicit paths and tags.

## Requirements

- `mulle-bash` in `PATH` (the launcher uses it)
- `sqlite3` with FTS5 and loadable extensions
- `jq`, `curl`, `flock`
- optional: [`sqlite-vec`](https://github.com/asg017/sqlite-vec) for full
  vector search (`vec0.so` or platform equivalent)
- standard tools: `awk`, `find`, `sed`, `sha256sum` / `shasum`, `stat`, `od`

On Debian/Ubuntu:

```sh
sudo apt install sqlite3 jq curl util-linux
sqlite3 :memory: "CREATE VIRTUAL TABLE t USING fts5(x);"
```

Docker is optional and is only needed for the embedding service.

`mulle-search` does not build or ship `sqlite-vec`. To enable full vector
search, install it separately and point `MULLE_SEARCH_SQLITE_VEC` at the
loadable object:

```sh
export MULLE_SEARCH_SQLITE_VEC=/path/to/vec0.so
```

Without the extension, queries keep semantic reranking of textual candidates
and log that full vector search is impaired. `mulle-search` looks for `vec0.*` in
`~/.mulle/var/docsearch/sqlite-vec`, `~/.local/lib/sqlite-vec`, and the usual
system `sqlite-vec` library directories; an explicit environment variable
wins. Inside `mulle-sde`, exported variables may be filtered, so use
`mulle-sde -DMULLE_SEARCH_SQLITE_VEC=/path/to/vec0.so search ...`.

## Quick start

From this checkout:

```sh
./mulle-search add --repo myproject /path/to/myproject
./mulle-search query --repo myproject "leak checking"
```

The default database is `~/.mulle/var/docsearch/index.db`. To use the command
without `./`, put the checkout on `PATH`:

```sh
export PATH="$PWD:$PATH"
mulle-search query "leak checking"
```

Embeddings are a separate, optional step:

```sh
mulle-search add --repo myproject /path/to/myproject
mulle-search index
mulle-search query --repo myproject "leak checking"
```

Without vectors, queries use textual search only. If an index has vectors but
they are incomplete or the embedding service is unavailable, the query fails
and asks for the embedding fix or an explicit `--textual` query instead of
silently degrading. With vectors and `sqlite-vec`, the query runs textual and
vector KNN retrieval independently and fuses both result lists with reciprocal
rank fusion.

## Status

Show the shared database state without changing it:

```sh
mulle-search status
mulle-sde search status
```

This reports the chunk count and how many chunks are vectorized, whether
`sqlite-vec` and the embedding service/model are available, and which search
mode the current state supports.

## Doctor

Diagnose the search database, `sqlite-vec`, and embedding setup:

```sh
mulle-search doctor
mulle-sde search doctor
```

The doctor reports the resolved `vec0` library, whether it loads, whether the
embedding model responds, schema and vector coverage, and prints concrete next
steps for the current machine. It also looks in common Node/npm locations for a
`vec0` library and tells you how to point `MULLE_SEARCH_SQLITE_VEC` at it.

The default embedding URL assumes an Ollama-compatible API on port `11435`.
The probe uses `POST /api/embed`; `GET /api/tags` distinguishes a missing model
from an unreachable service. Pass `--url` for another endpoint.

## List documents

List the searchable document selectors:

```sh
mulle-search list
mulle-sde search list
mulle-sde search list --kind howto
```

Selectors are printed one per line and can be passed to `mulle-search locate`
or `mulle-sde search show`.

### From mulle-sde

Inside a project, `mulle-sde search` discovers the project's
`asset/howto` / `asset/dox` docs, its dependencies, dependency howtos, and API
docs:

```sh
mulle-sde search "leak checking"       # update, then query
mulle-sde search --explain "leak"      # show why results rank where they do
mulle-sde search howto:memory          # howtos only
mulle-sde search howto: api: memory    # howtos and API docs
mulle-sde search docs:mmap             # project docs only
mulle-sde search update                # update project + dependencies
mulle-sde search add ./notes.md        # add an arbitrary file
mulle-sde search add ./asset/dox       # add an arbitrary directory
mulle-sde search add howto:/path/howto # add a howto corpus
mulle-sde search add api:/path/api     # add API documents
mulle-sde search deps                  # refresh dependency docs
mulle-sde search global                # add explicit/global howto brains
mulle-sde search index                 # add vectors for chunks without vectors
```

`mulle-sde search add` prefixes a path with `howto:`, `api:`, or `docs:` to
classify it. Unprefixed paths are docs. Use `deps` and `global` for scoped
updates; the lower-level `mulle-search add` exposes tagging and filtering flags.

Scope prefixes are additive: `howto: api:` searches both kinds. Global howtos
are opt-in. Use `mulle-sde search global de-re-debugging` to add a specific
subscription brain. Dependency documentation stays repo-scoped, so it is only
visible in projects that depend on it. Amalgamated repositories expose their
per-constituent `src/<name>/index.md` docs as separate `api:<name>` selectors.

If the local search index backend is unavailable, `mulle-sde search <term>`
falls back to live howto search, project `asset/howto`/`asset/dox` grep, and
`mulle-inspect api apropos`. Update commands are skipped in that case.

## Indexing

Create an empty database explicitly:

```sh
mulle-search create
mulle-search create --db /tmp/search.db
mulle-search create --db /tmp/search.db --force
```

`add` also creates the schema on demand, so `create` is only needed when you
want an empty database or want to replace one.

### Projects and directories

```sh
# Current directory, tagged as a repo
mulle-search add --repo myproject .

# Several roots for the same repo
mulle-search add --repo mulle-core ~/src/srcC/mulle-core ~/src/srcC/mulle-c-developer

# Mulle project docs
mulle-search add --repo myproject \
   --docs-dir asset/howto --docs-dir asset/dox \
   /path/to/myproject

# A globally visible source
mulle-search add --global ~/src/srcS/mulle-sde

# A single markdown file
mulle-search add ./notes.md

# Every markdown file below a directory
mulle-search add --all ./notes
```

By default only `README.md` and `dox/**/*.md` below each root are added.
Use `--all` to add every `*.md` below a directory, skipping API paths and
common build directories.
Use repeatable `--docs-dir <subdir>` to add `*.md` below selected
project-relative directories instead (for example `asset/howto` and
`asset/dox`). Re-running
`add` for a source updates that source's locations and removes files that
disappeared. Documents are content-addressed, so identical content shared by
several repos is stored once.

Re-tagging the same source with a different `--repo` changes visibility without
re-chunking or re-embedding it.

Each location records the file mtime (`stat` epoch seconds). Re-running `add`
applies two freshness rules:

- If the stored location mtime is newer than the file on disk, the file is
  skipped before hashing. An older checkout cannot replace a newer stored
  copy, even if the content differs.
- If the content hash and source tag are unchanged, nothing is written: no
  docs, chunks, vectors, locations, or source/meta updates. Touching a file
  without changing its content is therefore a no-op for the database.

A newer file with different content replaces the old document normally; old
chunks and vectors are pruned. If the database already contains embedding
vectors, `add` can still add new chunks, but the new chunks are not embedded. Run
`mulle-search index` to add the missing vectors.

### Howto brains

The default brain store is `~/.mulle/etc/howto/brains`.

```sh
# One brain, globally visible
mulle-search add --brain sde --global

# One brain, visible only to queries for MulleAudio
mulle-search add --brain MulleAudio --repo MulleAudio

# All brains (each still gets the tag supplied on this command)
mulle-search add --brains --global
```

`--brain` indexes exactly one brain and leaves the other brains untouched.
`--brains` indexes every brain in the store. A specific store can be supplied
with `--brains-dir`.

### Standalone howtos

A generated howto corpus, or one howto markdown file, can be added without
installing it as a brain:

```sh
mulle-search add --kind howto --global /path/to/howto
mulle-search add --kind howto --global /path/to/howto/coder/intro/index.md
```

Directory input is scanned for `*.md`. `BRAIN.md` is not a document; if it has
a `brain:` field, that name prefixes every selector. Document frontmatter
supplies `title`, `role`, `topic`, and `member`; the selector becomes
`howto:<brain>/<role>/<topic>` (plus `/<member>` when the member is not
`index`). Without a manifest the path or file name supplies the ref.

### API documents

API files are supplied explicitly, as one file or a directory of markdown:

```sh
mulle-search add --kind api --repo mulle-core \
   share/mulle-core/dox/api/toc/index.md
mulle-search add --kind api --global /path/to/api
```

- The title comes from the first markdown heading, unless `--title` is given.
- The location ref defaults to the repo name for one file, unless `--ref` is
  given. Directory input uses the relative path instead (`toc/index.md` becomes
  `toc`) so several API documents keep separate selectors.
- `<!-- Keywords: ... -->` is folded into the chunk title for search.
- `--ref` and `--title` are only valid with one API file, not a directory.

Typical API file locations are
`share/<repo>/dox/api/toc/index.md`, then `dox/TOC.md`, then `TOC.md`.

### Rebuilds

```sh
mulle-search add --rebuild --repo myproject .
```

`--rebuild` deletes the whole database, including vectors, and then indexes only
what is passed on that command. If you want a complete rebuild, re-run every
`add` command that contributes to the shared database afterwards.

## Querying

The default human output is a relevance-ordered list of selectors:

```text
howto:MulleAudio/debugger/mulle-audio
   ...reproducer for leak...
   ...continue with the second line of context...

docs:mulle-core:asset/dox/api/toc/index.md
   ...mulle_mmap_shared_memory...
   ...second line of context...
```

The selector can be passed to `mulle-sde search show` or `cat` to print the
document. `api`, `docs`, and `source` selectors are resolved through the search
index and printed directly; `howto` selectors delegate to the howto store.

```sh
mulle-sde search show howto:MulleAudio/debugger/mulle-audio
mulle-sde search cat api:mulle-core
mulle-sde search show docs:mulle-core:asset/dox/api/toc/index.md
```

`mulle-search locate <selector>` prints the absolute path without printing the
file contents.

### Query syntax

Bare terms are OR-ed, with textual and vector ranking deciding the order. This is
the natural-language default: `memory mapping` finds documents about either
concept, not only documents containing both literal tokens.

```sh
mulle-search query "memory mapping"       # memory OR mapping
mulle-search query "+memory mapping"      # memory required, mapping optional
mulle-search query "+memory +mapping"     # both required
mulle-search query "memory -mapping"      # memory, excluding mapping
mulle-search query '"memory mapping"'     # exact phrase
mulle-search query "howto:memory"         # howtos only
mulle-search query "howto: api: memory"   # howtos and API docs
mulle-search query "docs:mmap"            # project docs only
```

An embedded hyphen or caret is an AND group because the user typed one
compound token: `memory-mapped` becomes `(memory AND mapped)`. Uppercase
`AND`, `OR`, and `NOT` are also accepted.

### Scope

```sh
# Global sources plus myproject
mulle-search query --repo myproject "leak"

# Global sources plus several repos
mulle-search query --repo myproject --repo mulle-core "allocate"

# Ignore scope and search everything
mulle-search query --all "leak"

# No --repo means everything
mulle-search query "leak"
```

Options must precede the query. Use `--` if the query itself starts with `-`:

```sh
mulle-search query --repo myproject -- "-term"
```

### Output modes

```sh
# Ranked selector output (default)
mulle-search query --repo myproject "leak"

# Pipe-separated rows for scripts
mulle-search query --plain --repo myproject "leak"

# Flat JSON array
mulle-search query --json --repo myproject "leak" | jq

# Show normalized score, raw score, matched/total chunks, and term hits
mulle-search query --explain --repo myproject "leak"
```

Document scores are normalized by the document's total chunk count, so a
document does not rank higher merely because it has more chunks. `--explain`
adds the normalized score, the pre-normalization raw score, chunk counts, and
term hits to human output; `--plain` and `--json` append the matched and total
chunk counts. Other query options are `--limit`
(documents, default 10), `--n` (textual ranking candidates for fusion,
default 50), `--vector-n` (vector KNN candidates, default 200), `--textual`,
and `--db`.

## Embeddings

Embeddings are computed locally with Ollama. `mulle-search` never downloads a
model or starts a server by itself.

```sh
./mulle-search index
./mulle-search query "leak"
```

Defaults:

| Setting | Default |
|---|---|
| Ollama URL | `http://localhost:11435` |
| Model | `nomic-embed-text` |
| Batch size | 32 |
| RRF constant | 60 |

Embedding is incremental. `mulle-search index` computes vectors only for
chunks that do not have one yet. Use `index --rebuild` to drop all vectors and
recompute them. One embedding model is used per index; switching models drops
all existing vectors. If `sqlite-vec` is available, `index` also rebuilds the
`chunk_vec` KNN index from the stored vectors.

Use `--url`, `--model`, and `--batch` to override:

```sh
./mulle-search index \
   --url http://127.0.0.1:11435 \
   --model nomic-embed-text \
   --batch 32
```

Environment variables:

```sh
MULLE__SEARCH_EMBED_URL=http://127.0.0.1:11435
MULLE__SEARCH_EMBED_MODEL=nomic-embed-text
MULLE__SEARCH_EMBED_BATCH=32
MULLE__SEARCH_RRF_K=60
MULLE__SEARCH_VECTOR_N=200
MULLE__SEARCH_SQLITE_VEC=/path/to/vec0.so
```

Chunking can be tuned with `MULLE__SEARCH_CHUNK_MIN`,
`MULLE__SEARCH_CHUNK_MAX`, and `MULLE__SEARCH_CHUNK_OVERLAP` (characters).

## Local embedding service with Docker

The included Dockerfile starts Ollama, downloads `nomic-embed-text` on first
boot, and keeps the model in a Docker volume. It listens on port `11434` inside
the container; the examples map it to host port `11435` so it does not collide
with an existing Ollama on `11434`.

If an Ollama server with `nomic-embed-text` already listens on port `11435`,
skip the build and use it directly. If the container name `ollama-embed` or host
port `11435` is already in use, choose another name/port and pass the matching
`--url` to `mulle-search`.

Files:

```text
docker/ollama-embed/Dockerfile
docker/ollama-embed/entrypoint.sh
```

### Build

```sh
docker build -t mulle-search-ollama-embed docker/ollama-embed
```

### Run

```sh
docker volume create mulle-search-embed-models

docker run -d \
   --name ollama-embed \
   --restart unless-stopped \
   -p 127.0.0.1:11435:11434 \
   -v mulle-search-embed-models:/root/.ollama \
   -e OLLAMA_EMBED_MODEL=nomic-embed-text \
   -e OLLAMA_KEEP_ALIVE=30m \
   mulle-search-ollama-embed
```

Watch the model download and server startup:

```sh
docker logs -f ollama-embed
```

Wait for `Ollama is ready` and `Embedding model nomic-embed-text is ready`. The
model is only downloaded once per volume.

### Verify

```sh
curl -fsS http://127.0.0.1:11435/api/tags | jq

curl -fsS http://127.0.0.1:11435/api/embed \
   -H 'Content-Type: application/json' \
   -d '{"model":"nomic-embed-text","input":["mulle-search"]}' \
   | jq '.embeddings[0] | length'
```

The last command should print `768`.

Then use the service:

```sh
./mulle-search index --url http://127.0.0.1:11435
./mulle-search query --url http://127.0.0.1:11435 "leak"
```

Because `11435` and `nomic-embed-text` are the defaults, the explicit options
can be omitted.

### Manage

```sh
docker stop ollama-embed
docker start ollama-embed
docker exec ollama-embed ollama pull nomic-embed-text

# Remove the container but keep the downloaded model
docker rm -f ollama-embed

# Remove the model volume as well
docker volume rm mulle-search-embed-models
```

If the automatic pull failed, pull manually inside the container:

```sh
docker exec ollama-embed ollama pull nomic-embed-text
```

To use an already prepared model volume without a startup pull:

```sh
docker run -d \
   --name ollama-embed \
   -p 127.0.0.1:11435:11434 \
   -v mulle-search-embed-models:/root/.ollama \
   -e OLLAMA_EMBED_PULL=0 \
   mulle-search-ollama-embed
```

To rebuild against a different Ollama base image:

```sh
docker build \
   --build-arg OLLAMA_IMAGE=ollama/ollama:latest \
   -t mulle-search-ollama-embed docker/ollama-embed
```

The service runs on CPU by default. With the NVIDIA container toolkit, add
`--gpus all` to `docker run` if desired.

## Database notes

- Default: `~/.mulle/var/docsearch/index.db`; override with `--db`.
- The database is a cache. Deleting it is safe, but rebuilding it is manual.
- `locations.mtime_ns` stores the source file mtime in epoch seconds (the
  column name is historical); `docs.updated_at` and `sources.updated_at` are
  update timestamps. Query freshness comes from `locations.mtime_ns`.
- Schema version 5 adds source `repo` and `visibility` columns.
- Older or incompatible schemas are not migrated. `add` fails and asks for an
  explicit `add --rebuild`.
- A full rebuild is explicit: `add --rebuild` and then add all sources again.

## Tests

```sh
./test/run-test
bash -n mulle-search src/*.sh
shellcheck -S error -x mulle-search src/*.sh
shellcheck -s sh docker/ollama-embed/entrypoint.sh
```

The tests use Python for a fake Ollama endpoint; Docker is not needed to run
them.
