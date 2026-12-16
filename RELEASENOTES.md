### 0.1.1

* fix debian package dependency

## 0.1.0

* Initial release of `mulle-search`, a local, incremental full-text search
  database for markdown documentation: project docs, howto brains and API
  documents in one machine-wide database, scoped with `--repo` or `--global`
* Textual search through SQLite FTS5, with optional sqlite-vec KNN retrieval
  and embeddings from a local Ollama server
* Subcommands: add, create, doctor, embed, index, list, locate, query, status,
  version
