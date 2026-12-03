# shellcheck shell=bash


MULLE__SEARCH_COMMON_SH="included"


MULLE__SEARCH_SCHEMA_VERSION="5"

#
# Chunking parameters (characters). A markdown file is split into chunks of
# MIN..MAX characters at paragraph/blank-line/sentence boundaries, with a
# trailing-context OVERLAP carried into the next chunk.
#
MULLE__SEARCH_CHUNK_MIN="${MULLE__SEARCH_CHUNK_MIN:-200}"
MULLE__SEARCH_CHUNK_MAX="${MULLE__SEARCH_CHUNK_MAX:-1200}"
MULLE__SEARCH_CHUNK_OVERLAP="${MULLE__SEARCH_CHUNK_OVERLAP:-200}"


#
# Embedding parameters. Vectors are produced by a dedicated local Ollama
# container (`ollama-embed`, port 11435), separate from the paperless one, so
# there is no per-token cost. `nomic-embed-text` is unit length, 768-d.
#
MULLE__SEARCH_EMBED_URL="${MULLE__SEARCH_EMBED_URL:-http://localhost:11435}"
MULLE__SEARCH_EMBED_MODEL="${MULLE__SEARCH_EMBED_MODEL:-nomic-embed-text}"
MULLE__SEARCH_EMBED_BATCH="${MULLE__SEARCH_EMBED_BATCH:-32}"

#
# Reciprocal rank fusion constant (higher = flatter fusion).
#
MULLE__SEARCH_RRF_K="${MULLE_SEARCH_RRF_K:-${MULLE__SEARCH_RRF_K:-60}}"

#
# Optional vector search. This is a path to a loadable sqlite-vec extension
# (vec0.so, vec0.dylib, ...). Without it, query keeps the legacy BM25
# candidate rerank, but cannot retrieve semantically related documents that
# BM25 did not find.
#
MULLE__SEARCH_SQLITE_VEC="${MULLE_SEARCH_SQLITE_VEC:-${MULLE__SEARCH_SQLITE_VEC:-}}"
MULLE__SEARCH_VECTOR_N="${MULLE_SEARCH_VECTOR_N:-${MULLE__SEARCH_VECTOR_N:-200}}"


#
# The index lives in a single SQLite database, shared by every project on
# this machine. It is a cache, not a source of truth: it can be deleted and
# rebuilt at any time.
#
search::default_db_path()
{
   local home

   home="${HOME}"
   if [ -z "${home}" ]
   then
      r_determine_user_home_dir "${USER}"
      home="${RVAL}"
   fi

   r_filepath_concat "${home}" ".mulle" "var" "docsearch" "index.db"
}


#
# Global howto brain store, shared by every project.
#
search::default_brain_store()
{
   RVAL="${MULLE_BRAIN_HOME:-${HOME}/.mulle/etc/howto/brains}"
}



#
# Resolve the sqlite-vec extension path. The environment variable may point
# to the loadable object itself or to a directory containing vec0.*.
#
search::vec::r_extension()
{
   log_entry "search::vec::r_extension" "$@"

   local candidate
   local extension

   extension="${MULLE__SEARCH_SQLITE_VEC:-}"
   if [ -z "${extension}" ]
   then
      local dir

      for dir in \
         "${HOME}/.mulle/var/docsearch/sqlite-vec" \
         "${HOME}/.mulle/lib/sqlite-vec" \
         "${HOME}/.local/lib/sqlite-vec" \
         "/usr/local/lib/sqlite-vec" \
         "/usr/lib/sqlite-vec" \
         "/opt/homebrew/lib/sqlite-vec"
      do
         for candidate in vec0.so vec0.dylib vec0.dll vec0
         do
            if [ -f "${dir}/${candidate}" ]
            then
               RVAL="${dir}/${candidate}"
               return 0
            fi
         done
      done

      RVAL=""
      return 1
   fi

   if [ -d "${extension}" ]
   then
      for candidate in vec0.so vec0.dylib vec0.dll vec0
      do
         if [ -f "${extension}/${candidate}" ]
         then
            RVAL="${extension}/${candidate}"
            return 0
         fi
      done

      RVAL=""
      return 1
   fi

   if [ ! -f "${extension}" ]
   then
      RVAL=""
      return 1
   fi

   RVAL="${extension}"
}


#
# Find vec0 in common Node/npm locations when it is not configured. This is
# only for diagnostics; nothing is loaded until MULLE_SEARCH_SQLITE_VEC is set.
#
search::vec::r_extra_extension()
{
   log_entry "search::vec::r_extra_extension" "$@"

   local candidate

   if [ -n "${MULLE__SEARCH_SQLITE_VEC}" ]
   then
      RVAL=""
      return 1
   fi

   for candidate in \
      "${HOME}"/.nvm/versions/node/*/lib/node_modules/*/node_modules/sqlite-vec-*/vec0.so \
      "${HOME}"/.nvm/versions/node/*/lib/node_modules/*/node_modules/sqlite-vec-*/vec0.dylib \
      "${HOME}"/.npm-global/lib/node_modules/*/node_modules/sqlite-vec-*/vec0.* \
      "${HOME}"/.local/lib/node_modules/*/node_modules/sqlite-vec-*/vec0.* \
      /usr/local/lib/node_modules/*/node_modules/sqlite-vec-*/vec0.*
   do
      if [ -f "${candidate}" ]
      then
         RVAL="${candidate}"
         return 0
      fi
   done

   RVAL=""
   return 1
}


#
# Run sqlite3 with the vector extension loaded. Callers can pass the usual
# sqlite3 options and SQL after the database path.
#
search::vec::sqlite3()
{
   log_entry "search::vec::sqlite3" "$@"

   local extension

   search::vec::r_extension || return 1
   extension="${RVAL}"

   sqlite3 -cmd ".load \"${extension}\"" "$@"
}


#
# Probe the embedding service. RVAL is the human-readable state and
# SEARCH_EMBED_STATE is one of: available, tools, no_service, model_missing,
# request_failed.
#
search::embed::r_state()
{
   log_entry "search::embed::r_state" "$@"

   local model="$1"
   local url="$2"
   local payload
   local response

   SEARCH_EMBED_STATE=""

   if ! command -v curl >/dev/null 2>&1 || ! command -v jq >/dev/null 2>&1
   then
      RVAL="unavailable (curl or jq missing)"
      SEARCH_EMBED_STATE="tools"
      return 1
   fi

   payload="`jq -nc --arg model "${model}" '{model:$model,input:"doctor"}'`"
   response="`curl -sS --max-time 10 \
      -H 'Content-Type: application/json' \
      -d "${payload}" \
      "${url}/api/embed" 2>/dev/null`"

   if printf '%s' "${response}" \
      | jq -e '(.embeddings[0] // .embedding) | length > 0' \
         >/dev/null 2>&1
   then
      RVAL="available (${model})"
      SEARCH_EMBED_STATE="available"
      return 0
   fi

   response="`curl -sS --max-time 2 "${url}/api/tags" 2>/dev/null`"
   if [ -z "${response}" ]
   then
      RVAL="unavailable (no response from ${url})"
      SEARCH_EMBED_STATE="no_service"
      return 1
   fi

   if ! printf '%s' "${response}" \
      | jq -e --arg model "${model}" \
         '[.models[]?.name] | any(. == $model or startswith($model + ":"))' \
         >/dev/null 2>&1
   then
      RVAL="unavailable (model \"${model}\" not installed)"
      SEARCH_EMBED_STATE="model_missing"
      return 1
   fi

   RVAL="unavailable (embedding request failed)"
   SEARCH_EMBED_STATE="request_failed"
   return 1
}


#
# True if the current database has a populated vec0 table for the model.
#
search::vec::has_index()
{
   log_entry "search::vec::has_index" "$@"

   local count
   local dbpath="$1"
   local esc_model
   local model="$2"

   search::vec::r_extension || return 1

   count="`search::vec::sqlite3 "${dbpath}" \
      "SELECT count(*) FROM sqlite_master
        WHERE type = 'table' AND name = 'chunk_vec';" 2>/dev/null`" \
      || return 1
   [ "${count}" = "1" ] || return 1

   esc_model="`printf '%s' "${model}" | sed "s/'/''/g"`"
   count="`search::vec::sqlite3 "${dbpath}" \
      "SELECT count(*) FROM chunk_vec WHERE model = '${esc_model}';" 2>/dev/null`" \
      || return 1
   [ -n "${count}" ] && [ "${count}" -gt 0 ]
}


#
# Build or refresh the vec0 table from chunk_vectors. This is additive: the
# JSON vectors remain the source of truth and legacy rerank still works when
# sqlite-vec is absent.
#
search::vec::ensure()
{
   log_entry "search::vec::ensure" "$@"

   local dbpath="$1"
   local dim
   local existing
   local extension
   local meta_dim
   local rebuild

   search::vec::r_extension || return 1
   extension="${RVAL}"

   dim="`sqlite3 "${dbpath}" \
      "SELECT dim FROM chunk_vectors WHERE dim IS NOT NULL AND dim > 0 LIMIT 1;" 2>/dev/null`"
   [ -z "${dim}" ] && return 0

   case "${dim}" in
      ''|*[!0-9]*)
         return 1
      ;;
   esac

   meta_dim="`sqlite3 "${dbpath}" \
      "SELECT value FROM meta WHERE key = 'vec_dim';" 2>/dev/null`"
   existing="`sqlite3 "${dbpath}" \
      "SELECT sql FROM sqlite_master WHERE type = 'table' AND name = 'chunk_vec';" 2>/dev/null`"

   rebuild="NO"
   if [ "${meta_dim}" != "${dim}" ]
   then
      rebuild="YES"
   fi

   if [ -n "${existing}" ]
   then
      case "${existing}" in
         *"float[${dim}]"*)
         ;;

         *)
            rebuild="YES"
         ;;
      esac
   fi

   if [ "${rebuild}" = "YES" ]
   then
      search::vec::sqlite3 "${dbpath}" \
         "DROP TABLE IF EXISTS chunk_vec;
          DELETE FROM meta WHERE key IN ('vec_dim');" >/dev/null \
         || return 1
      existing=""
   fi

   if [ -z "${existing}" ]
   then
      search::vec::sqlite3 "${dbpath}" \
         "CREATE VIRTUAL TABLE chunk_vec USING vec0(
             chunk_id INTEGER PRIMARY KEY,
             embedding float[${dim}] distance_metric=cosine,
             model TEXT);
          INSERT INTO meta (key, value) VALUES ('vec_dim', '${dim}')
             ON CONFLICT(key) DO UPDATE SET value = excluded.value;" >/dev/null \
         || return 1
   fi

   search::vec::sqlite3 "${dbpath}" \
      "DELETE FROM chunk_vec;
       INSERT INTO chunk_vec (chunk_id, embedding, model)
         SELECT chunk_id, vec, model FROM chunk_vectors;" >/dev/null \
      || return 1
}
