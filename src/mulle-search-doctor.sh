# shellcheck shell=bash


MULLE__SEARCH_DOCTOR_SH="included"


if [ -z "${MULLE__SEARCH_COMMON_SH}" ]
then
   . "${MULLE__SEARCH_LIBEXEC_DIR}/mulle-search-common.sh"
fi


DOCTOR_ADVICE=""
DOCTOR_ISSUES=0


search::doctor::usage()
{
   [ "$#" -ne 0 ] && log_error "$*"

   include "usage"

   cat <<EOF >&2
Usage:
   ${MULLE_USAGE_NAME} doctor [options]

   Read-only vector-search diagnostic. Prints "Next steps" for failures.

Checks:
   sqlite3 / FTS5
   vec0 discovery, load, vec_version()
   POST /api/embed, with GET /api/tags for model diagnosis
   schema, chunk/vector coverage, chunk_vec

   Exit status is 0 when healthy, 1 when issues remain.

Options:
   --db <path>     : search database
                     (default: ~/.mulle/var/docsearch/index.db)
   --model <name>  : embedding model
                     (default: stored embed_model or ${MULLE__SEARCH_EMBED_MODEL})
   --url <url>     : Ollama base URL (default: ${MULLE__SEARCH_EMBED_URL})

   The default URL assumes an Ollama-compatible API on port 11435. The
   embedding probe uses POST /api/embed; GET /api/tags distinguishes a
   missing model from an unreachable service. Use --url for other endpoints.
EOF
   exit 1
}


search::doctor::line()
{
   printf '%-16s %s\n' "$1" "$2"
}


search::doctor::advice()
{
   if [ -z "${DOCTOR_ADVICE}" ]
   then
      DOCTOR_ADVICE="$1"
   else
      DOCTOR_ADVICE="${DOCTOR_ADVICE}
$1"
   fi
}


search::doctor::issue()
{
   DOCTOR_ISSUES=$(( DOCTOR_ISSUES + 1 ))
}


search::doctor::do()
{
   log_entry "search::doctor::do" "$@"

   local chunk_count="0"
   local chunk_vec
   local dbpath=""
   local extension=""
   local has_chunk_vectors="NO"
   local model=""
   local model_given="NO"
   local schema
   local sqlite_version
   local stored_model=""
   local embed_model
   local url="${MULLE__SEARCH_EMBED_URL:-http://localhost:11435}"
   local vcount="0"
   local vec_usable="NO"
   local vec_version

   while [ "$#" -ne 0 ]
   do
      case "$1" in
         -h*|--help|help)
            search::doctor::usage
         ;;

         --db)
            [ "$#" -eq 1 ] && search::doctor::usage "Missing argument to \"$1\""
            shift
            dbpath="$1"
         ;;

         --model)
            [ "$#" -eq 1 ] && search::doctor::usage "Missing argument to \"$1\""
            shift
            model="$1"
            model_given="YES"
         ;;

         --url)
            [ "$#" -eq 1 ] && search::doctor::usage "Missing argument to \"$1\""
            shift
            url="$1"
         ;;

         --)
            shift
            break
         ;;

         -*)
            search::doctor::usage "Unknown option \"$1\""
         ;;

         *)
            search::doctor::usage "Unexpected argument \"$1\""
         ;;
      esac

      shift
   done

   [ "$#" -ne 0 ] && search::doctor::usage "Unexpected argument \"$1\""

   if [ -z "${dbpath}" ]
   then
      search::default_db_path
      dbpath="${RVAL}"
   fi

   if command -v sqlite3 >/dev/null 2>&1
   then
      sqlite_version="`sqlite3 --version 2>/dev/null | awk '{ print $1 }'`"
      if sqlite3 ":memory:" "CREATE VIRTUAL TABLE _doctor_fts USING fts5(x);" 2>/dev/null
      then
         search::doctor::line "sqlite3:" "available (${sqlite_version}, FTS5)"
      else
         search::doctor::line "sqlite3:" "available (${sqlite_version}, no FTS5)"
         search::doctor::issue
         search::doctor::advice "${C_VERBOSE}Install sqlite3 with FTS5 support:
${C_RESET_BOLD}   apt install sqlite3        ${C_VERBOSE}# Debian/Ubuntu
${C_RESET_BOLD}   brew install sqlite3       ${C_VERBOSE}# macOS"
      fi
   else
      search::doctor::line "sqlite3:" "missing"
      search::doctor::issue
      search::doctor::advice "${C_VERBOSE}Install sqlite3 with FTS5 support:
${C_RESET_BOLD}   apt install sqlite3        ${C_VERBOSE}# Debian/Ubuntu
${C_RESET_BOLD}   brew install sqlite3       ${C_VERBOSE}# macOS"
   fi

   if search::vec::r_extension
   then
      extension="${RVAL}"
      vec_version="`sqlite3 -bail -cmd ".load \"${extension}\"" ":memory:" "SELECT vec_version();" 2>/dev/null`"
      if [ -n "${vec_version}" ]
      then
         search::doctor::line "sqlite-vec:" "available (${extension}, ${vec_version})"
         vec_usable="YES"
      else
         search::doctor::line "sqlite-vec:" "unusable (${extension})"
         search::doctor::issue
         search::doctor::advice "${C_VERBOSE}sqlite3 could not load vec0:
${C_RESET_BOLD}   ${extension}
${C_INFO}Install a matching sqlite-vec build for this sqlite3."
      fi
   elif search::vec::r_extra_extension
   then
      extension="${RVAL}"
      search::doctor::line "sqlite-vec:" "found but not configured (${extension})"
      search::doctor::issue
      search::doctor::advice "${C_VERBOSE}Set the discovered sqlite-vec library:
${C_RESET_BOLD}   mulle-sde env --this-host set MULLE_SEARCH_SQLITE_VEC \"${extension}\""
   else
      search::doctor::line "sqlite-vec:" "unavailable"
      search::doctor::issue
      search::doctor::advice "${C_VERBOSE}Install sqlite-vec:
${C_INFO}Looked in ~/.mulle/var/docsearch/sqlite-vec, ~/.local/lib/sqlite-vec,
system sqlite-vec directories, and common Node/npm locations.
${C_VERBOSE}Download vec0.so (Linux) or vec0.dylib (macOS):
${C_RESET_BOLD}   https://github.com/asg017/sqlite-vec/releases
${C_VERBOSE}Then:
${C_RESET_BOLD}   mkdir -p ~/.mulle/var/docsearch/sqlite-vec
${C_RESET_BOLD}   cp vec0.* ~/.mulle/var/docsearch/sqlite-vec/
${C_VERBOSE}Or point Mulle at the library:
${C_RESET_BOLD}   mulle-sde env --this-host set MULLE_SEARCH_SQLITE_VEC \"/path/to/vec0.so\""
   fi

   if [ "${model_given}" = "NO" ] && [ -f "${dbpath}" ]
   then
      embed_model="`sqlite3 "${dbpath}" "SELECT value FROM meta WHERE key = 'embed_model';" 2>/dev/null`"
      stored_model="${embed_model}"
   fi
   if [ "${model_given}" = "NO" ] && [ -n "${stored_model}" ]
   then
      model="${stored_model}"
   fi
   if [ -z "${model}" ]
   then
      model="${MULLE__SEARCH_EMBED_MODEL}"
   fi

   search::embed::r_state "${model}" "${url}"
   search::doctor::line "Indexing:" "${RVAL}"
   if [ "${SEARCH_EMBED_STATE}" != "available" ]
   then
      search::doctor::issue
      case "${SEARCH_EMBED_STATE}" in
         tools)
            search::doctor::advice "${C_VERBOSE}Install curl and jq:
${C_RESET_BOLD}   apt install curl jq        ${C_VERBOSE}# Debian/Ubuntu
${C_RESET_BOLD}   brew install curl jq       ${C_VERBOSE}# macOS"
         ;;

         no_service)
            search::doctor::advice "${C_VERBOSE}Start the embedding service (documented Docker setup):
${C_RESET_BOLD}   docker run -d --name ollama-embed -p 11435:11434 ollama/ollama
${C_RESET_BOLD}   docker exec ollama-embed ollama pull ${model}
${C_INFO}Or point --url / MULLE_SEARCH_EMBED_URL at an existing Ollama."
         ;;

         model_missing)
            search::doctor::advice "${C_VERBOSE}Install the embedding model:
${C_RESET_BOLD}   docker exec ollama-embed ollama pull ${model}"
         ;;

         *)
            search::doctor::advice "${C_VERBOSE}Check the embedding service log:
${C_RESET_BOLD}   docker logs ollama-embed"
         ;;
      esac
   fi

   if [ ! -f "${dbpath}" ]
   then
      search::doctor::line "Database:" "missing (${dbpath})"
      search::doctor::issue
      search::doctor::advice "${C_VERBOSE}Build the search database and vectors:
${C_RESET_BOLD}   mulle-sde search update
${C_RESET_BOLD}   mulle-sde search index"
   else
      search::doctor::line "Database:" "${dbpath}"

      schema="`sqlite3 "${dbpath}" "SELECT value FROM meta WHERE key = 'schema_version';" 2>/dev/null`"
      if [ "${schema}" = "${MULLE__SEARCH_SCHEMA_VERSION}" ]
      then
         search::doctor::line "Schema:" "${schema} (current)"
      else
         search::doctor::line "Schema:" "${schema:-unknown} (need ${MULLE__SEARCH_SCHEMA_VERSION})"
         search::doctor::issue
         search::doctor::advice "${C_VERBOSE}Rebuild the search database:
${C_RESET_BOLD}   mulle-sde search create --force
${C_RESET_BOLD}   mulle-sde search update
${C_RESET_BOLD}   mulle-sde search index"
      fi

      if sqlite3 "${dbpath}" \
         "SELECT count(*) FROM sqlite_master WHERE type = 'table' AND name = 'chunks';" 2>/dev/null \
         | grep -qx 1
      then
         chunk_count="`sqlite3 "${dbpath}" "SELECT count(*) FROM chunks;" 2>/dev/null`"
      fi

      if sqlite3 "${dbpath}" \
         "SELECT count(*) FROM sqlite_master WHERE type = 'table' AND name = 'chunk_vectors';" 2>/dev/null \
         | grep -qx 1
      then
         has_chunk_vectors="YES"
         vcount="`sqlite3 "${dbpath}" "SELECT count(*) FROM chunk_vectors;" 2>/dev/null`"
         vcount="${vcount:-0}"
      fi

      search::doctor::line "Chunks:" "${chunk_count:-0} (${vcount:-0} vectorized)"

      if [ "${chunk_count:-0}" -gt 0 ] && [ "${has_chunk_vectors}" = "NO" ]
      then
         search::doctor::issue
         search::doctor::advice "${C_VERBOSE}The database has no chunk_vectors table. Rebuild it:
${C_RESET_BOLD}   mulle-sde search create --force
${C_RESET_BOLD}   mulle-sde search update
${C_RESET_BOLD}   mulle-sde search index"
      elif [ "${chunk_count:-0}" -gt 0 ] && [ "${vcount:-0}" -eq 0 ]
      then
         search::doctor::issue
         search::doctor::advice "${C_VERBOSE}Build the vector index:
${C_RESET_BOLD}   mulle-sde search index"
      elif [ "${vcount:-0}" -lt "${chunk_count:-0}" ]
      then
         search::doctor::issue
         search::doctor::advice "${C_VERBOSE}Finish indexing the vectors:
${C_RESET_BOLD}   mulle-sde search index"
      fi

      if [ "${vec_usable}" = "YES" ] && [ "${vcount:-0}" -gt 0 ]
      then
         if ! sqlite3 "${dbpath}" \
            "SELECT count(*) FROM sqlite_master WHERE type = 'table' AND name = 'chunk_vec';" 2>/dev/null \
            | grep -qx 1
         then
            search::doctor::issue
            search::doctor::advice "${C_VERBOSE}Build the sqlite-vec table:
${C_RESET_BOLD}   mulle-sde search index"
         else
            chunk_vec="`search::vec::sqlite3 "${dbpath}" "SELECT count(*) FROM chunk_vec;" 2>/dev/null`"
            if [ -n "${chunk_vec}" ] && [ "${chunk_vec}" -ge "${vcount:-0}" ]
            then
               search::doctor::line "Vector table:" "ready (${chunk_vec} rows)"
            else
               search::doctor::line "Vector table:" "incomplete (${chunk_vec:-0}/${vcount} rows)"
               search::doctor::issue
               search::doctor::advice "${C_VERBOSE}Refresh the sqlite-vec table:
${C_RESET_BOLD}   mulle-sde search index"
            fi
         fi
      fi
   fi

   if [ "${DOCTOR_ISSUES}" -eq 0 ]
   then
      search::doctor::line "Doctor:" "OK"
      return 0
   fi

   search::doctor::line "Doctor:" "${DOCTOR_ISSUES} issue(s)"
   printf '\n'
   _log_info "Next steps:
${DOCTOR_ADVICE}"
   return 1
}


search::doctor::main()
{
   log_entry "search::doctor::main" "$@"

   search::doctor::do "$@"
}
