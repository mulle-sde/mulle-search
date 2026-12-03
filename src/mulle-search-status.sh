# shellcheck shell=bash


MULLE__SEARCH_STATUS_SH="included"


if [ -z "${MULLE__SEARCH_COMMON_SH}" ]
then
   . "${MULLE__SEARCH_LIBEXEC_DIR}/mulle-search-common.sh"
fi


search::status::usage()
{
   [ "$#" -ne 0 ] && log_error "$*"

   include "usage"

   cat <<EOF >&2
Usage:
   ${MULLE_USAGE_NAME} status [options]

   Show the chunk count, vector coverage, sqlite-vec, and embedding state. The
   status command never changes the database.

Options:
   --db <path>     : database path (default: ~/.mulle/var/docsearch/index.db)
   --model <name>  : expected embedding model (default: stored or configured)
   --url <url>     : Ollama base URL (default: http://localhost:11435)
EOF
   exit 1
}


search::status::line()
{
   printf '%-16s %s\n' "$1" "$2"
}


search::status::table_exists()
{
   local dbpath="$1"
   local table="$2"
   local count

   count="`sqlite3 "${dbpath}" \
      "SELECT count(*) FROM sqlite_master WHERE type = 'table' AND name = '${table}';" 2>/dev/null`"
   [ "${count}" = "1" ]
}


search::status::meta_value()
{
   local dbpath="$1"
   local key="$2"

   sqlite3 "${dbpath}" \
      "SELECT value FROM meta WHERE key = '${key}';" 2>/dev/null
}


search::status::do()
{
   log_entry "search::status::do" "$@"

   local chunk_count="0"
   local dbpath=""
   local extension=""
   local has_chunk_vec="NO"
   local model=""
   local model_given="NO"
   local stored_model=""
   local url="${MULLE__SEARCH_EMBED_URL:-http://localhost:11435}"
   local vcount="0"

   while [ "$#" -ne 0 ]
   do
      case "$1" in
         -h*|--help|help)
            search::status::usage
         ;;

         --db)
            [ "$#" -eq 1 ] && search::status::usage "Missing argument to \"$1\""
            shift
            dbpath="$1"
         ;;

         --model)
            [ "$#" -eq 1 ] && search::status::usage "Missing argument to \"$1\""
            shift
            model="$1"
            model_given="YES"
         ;;

         --url)
            [ "$#" -eq 1 ] && search::status::usage "Missing argument to \"$1\""
            shift
            url="$1"
         ;;

         -*)
            search::status::usage "Unknown option \"$1\""
         ;;

         *)
            search::status::usage "Unexpected argument \"$1\""
         ;;
      esac

      shift
   done

   if [ -z "${dbpath}" ]
   then
      search::default_db_path
      dbpath="${RVAL}"
   fi

   search::status::line "Database:" "${dbpath}"

   if [ ! -f "${dbpath}" ]
   then
      search::status::line "Contents:" "missing"
      return 0
   fi

   if ! command -v sqlite3 >/dev/null 2>&1
   then
      fail "sqlite3 not found in PATH"
   fi

   chunk_count=0
   if search::status::table_exists "${dbpath}" "chunks"
   then
      chunk_count="`sqlite3 "${dbpath}" "SELECT count(*) FROM chunks;" 2>/dev/null`"
   fi

   vcount=0
   if search::status::table_exists "${dbpath}" "chunk_vectors"
   then
      vcount="`sqlite3 "${dbpath}" "SELECT count(*) FROM chunk_vectors;" 2>/dev/null`"
      vcount="${vcount:-0}"
      stored_model="`search::status::meta_value "${dbpath}" "embed_model"`"
   fi

   search::status::line "Chunks:" "${chunk_count:-0} (${vcount:-0} vectorized)"

   if search::vec::r_extension
   then
      extension="${RVAL}"
      search::status::line "sqlite-vec:" "available"
   elif search::vec::r_extra_extension
   then
      search::status::line "sqlite-vec:" "found but not configured (${RVAL})"
   else
      search::status::line "sqlite-vec:" "unavailable"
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
   search::status::line "Indexing:" "${RVAL}"

   if [ "${vcount:-0}" -gt 0 ]
   then
      if [ "${vcount}" -lt "${chunk_count:-0}" ]
      then
         search::status::line "Search:" "textual only; vector index incomplete (run \"mulle-sde search index\")"
      else
         has_chunk_vec="NO"
         if search::status::table_exists "${dbpath}" "chunk_vec"
         then
            has_chunk_vec="YES"
         fi
         if [ "${has_chunk_vec}" = "YES" ] && [ -n "${extension}" ]
         then
            search::status::line "Search:" "textual plus vector KNN"
         else
            search::status::line "Search:" "textual plus semantic rerank"
         fi
      fi
   else
      search::status::line "Search:" "textual only"
   fi
}


search::status::main()
{
   log_entry "search::status::main" "$@"

   search::status::do "$@"
}
