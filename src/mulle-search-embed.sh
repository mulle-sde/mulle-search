# shellcheck shell=bash


MULLE__SEARCH_EMBED_SH="included"


if [ -z "${MULLE__SEARCH_COMMON_SH}" ]
then
   . "${MULLE__SEARCH_LIBEXEC_DIR}/mulle-search-common.sh"
fi


search::embed::usage()
{
   [ "$#" -ne 0 ] && log_error "$*"

   include "usage"

   cat <<EOF >&2
Usage:
   ${MULLE_USAGE_NAME} embed [options]

   Compute and store vectors for chunks. Missing vectors are
   embedded incrementally, so adding documents does not recompute the whole
   vector set. Vectors come from a local Ollama server, so there is no
   per-token cost. If the sqlite-vec extension is available, the vec0 KNN
   table is rebuilt from the stored vectors.

Options:
   --batch <n>     : chunks per request (default: 32)
   --db <path>     : database path (default: ~/.mulle/var/docsearch/index.db)
   --model <name>  : embedding model (default: nomic-embed-text)
   --rebuild       : drop all existing vectors and recompute
   --url <url>     : Ollama base URL (default: http://localhost:11435)

Environment:
   MULLE__SEARCH_EMBED_URL, MULLE__SEARCH_EMBED_MODEL, MULLE__SEARCH_EMBED_BATCH
EOF
   exit 1
}


#
# Store one batch. $1 is the JSON array [{id,text}], $2 the model, $3 the url.
#
search::embed::store_batch()
{
   log_entry "search::embed::store_batch" "$@"

   local slice="$1"
   local model="$2"
   local url="$3"
   local sqlfile="$4"

   local payload
   local response
   local vecs
   local dim
   local count

   payload="`printf '%s' "${slice}" | jq -c --arg m "${model}" '{model: $m, input: [ .[] | "\(.title)\n\(.text)" ]}'`"
   if [ -z "${payload}" ]
   then
      fail "Could not build embedding request"
   fi

   response="`printf '%s' "${payload}" | curl -sS --max-time 300 \
                  -H 'Content-Type: application/json' \
                  --data-binary @- "${url}/api/embed"`"
   if [ -z "${response}" ]
   then
      fail "No response from Ollama at \"${url}\""
   fi

   if printf '%s' "${response}" | jq -e '.error' >/dev/null 2>&1
   then
      fail "Ollama: `printf '%s' "${response}" | jq -r '.error'`. Try \"ollama pull ${model}\"."
   fi

   vecs="`printf '%s' "${response}" | jq -c '.embeddings' 2>/dev/null`"
   if [ -z "${vecs}" ] || [ "${vecs}" = "null" ]
   then
      fail "Ollama response has no vectors"
   fi

   dim="`printf '%s' "${vecs}" | jq -r '.[0] | length'`"
   count="`printf '%s' "${slice}" | jq -r 'length'`"
   if [ "`printf '%s' "${vecs}" | jq -r 'length'`" != "${count}" ]
   then
      fail "Ollama returned a different number of vectors than inputs"
   fi

   local esc_model
   local cid
   local vec
   local slicefile
   local vecfile

   esc_model="`printf '%s' "${model}" | sed "s/'/''/g"`"

   #
   # Pair ids with vectors through temp files: a batch of vectors easily
   # exceeds the kernel's per-argument limit, so it cannot go through `-v`.
   #
   r_make_tmp; slicefile="${RVAL}"
   r_make_tmp; vecfile="${RVAL}"
   printf '%s' "${slice}" > "${slicefile}"
   printf '%s' "${vecs}" > "${vecfile}"

   while IFS=$'\t' read -r cid vec
   do
      [ -z "${cid}" ] && continue
      printf "INSERT OR REPLACE INTO chunk_vectors (chunk_id, model, dim, vec) VALUES (%s, '%s', %s, '%s');\n" \
         "${cid}" "${esc_model}" "${dim}" "${vec}"
   done < <(jq -nr --slurpfile cs "${slicefile}" --slurpfile vs "${vecfile}" '
      $cs[0] as $chunks
      | $vs[0] as $vecs
      | [ range(0; ($chunks|length)) as $i
            | "\($chunks[$i].id)\t\($vecs[$i]|tojson)" ]
      | .[]') >> "${sqlfile}"

   exekutor rm -f "${slicefile}" "${vecfile}"
}


search::embed::do()
{
   log_entry "search::embed::do" "$@"

   local dbpath
   local model="${MULLE__SEARCH_EMBED_MODEL}"
   local url="${MULLE__SEARCH_EMBED_URL}"
   local batch="${MULLE__SEARCH_EMBED_BATCH}"
   local rebuild="NO"

   while [ "$#" -ne 0 ]
   do
      case "$1" in
         -h*|--help|help)
            search::embed::usage
         ;;

         --db)
            [ "$#" -eq 1 ] && search::embed::usage "Missing argument to \"$1\""
            shift
            dbpath="$1"
         ;;

         --model)
            [ "$#" -eq 1 ] && search::embed::usage "Missing argument to \"$1\""
            shift
            model="$1"
         ;;

         --url)
            [ "$#" -eq 1 ] && search::embed::usage "Missing argument to \"$1\""
            shift
            url="$1"
         ;;

         --batch)
            [ "$#" -eq 1 ] && search::embed::usage "Missing argument to \"$1\""
            shift
            batch="$1"
         ;;

         --rebuild)
            rebuild="YES"
         ;;

         -*)
            search::embed::usage "Unknown option \"$1\""
         ;;

         *)
            search::embed::usage "Unexpected argument \"$1\""
         ;;
      esac

      shift
   done

   if [ -z "${model}" ]
   then
      search::embed::usage "Missing embedding model"
   fi

   if [ -z "${dbpath}" ]
   then
      search::default_db_path
      dbpath="${RVAL}"
   fi

   if [ ! -f "${dbpath}" ]
   then
      fail "No search database at \"${dbpath}\". Run \"${MULLE_USAGE_NAME} add\" or \"mulle-sde search update\" first."
   fi

   local tool

   for tool in sqlite3 curl jq
   do
      if ! command -v "${tool}" >/dev/null 2>&1
      then
         fail "${tool} not found in PATH"
      fi
   done

   if ! sqlite3 "${dbpath}" "SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'chunk_vectors';" \
         | grep -q chunk_vectors
   then
      fail "Database \"${dbpath}\" is too old. Run \"${MULLE_USAGE_NAME} add --rebuild\" first."
   fi

   r_mkdir_parent_if_missing "${dbpath}"

   if command -v flock >/dev/null 2>&1
   then
      exec 9>"${dbpath}.lock"
      flock -x 9
   fi

   local esc_model
   local stored_model

   esc_model="`printf '%s' "${model}" | sed "s/'/''/g"`"

   #
   # One embedding model per index. The model that produced the stored
   # vectors is remembered in meta; a different model invalidates them.
   #
   stored_model="`sqlite3 "${dbpath}" "SELECT value FROM meta WHERE key = 'embed_model';" 2>/dev/null`"
   if [ -z "${stored_model}" ]
   then
      stored_model="`sqlite3 "${dbpath}" "SELECT model FROM chunk_vectors GROUP BY model LIMIT 1;" 2>/dev/null`"
   fi

   if [ "${rebuild}" = "YES" ]
   then
      sqlite3 "${dbpath}" "DELETE FROM chunk_vectors; DELETE FROM meta WHERE key = 'embed_model';" \
         || fail "Could not clear vectors"
   elif [ -n "${stored_model}" ] && [ "${stored_model}" != "${model}" ]
   then
      log_warning "Embedding model changed from \"${stored_model}\" to \"${model}\", dropping all vectors"
      sqlite3 "${dbpath}" "DELETE FROM chunk_vectors; DELETE FROM meta WHERE key = 'embed_model';" \
         || fail "Could not clear vectors"
   fi

   sqlite3 "${dbpath}" "INSERT OR REPLACE INTO meta (key, value) VALUES ('embed_model', '${esc_model}');" \
      || fail "Could not record embedding model"

   local rows
   local total
   local embedded

   rows="`sqlite3 -json "${dbpath}" "SELECT c.id AS id, c.title AS title, c.text AS text
      FROM chunks c
      LEFT JOIN chunk_vectors v
        ON v.chunk_id = c.id AND v.model = '${esc_model}'
      WHERE v.chunk_id IS NULL;"`"
   if [ -z "${rows}" ]
   then
      rows="[]"
   fi

   total="`printf '%s' "${rows}" | jq -r 'length'`"
   if [ "${total}" = "0" ]
   then
      if ! search::vec::ensure "${dbpath}"
      then
         log_info "sqlite-vec extension not available; vector index not built"
      fi
      log_info "All chunks already have vectors for \"${model}\""
      return 0
   fi

   local existing

   existing="`sqlite3 "${dbpath}" \
      "SELECT count(*) FROM chunk_vectors WHERE model = '${esc_model}';"`"
   if [ -n "${existing}" ] && [ "${existing}" -gt 0 ]
   then
      log_info "Indexing ${total} missing chunk(s) with \"${model}\""
   else
      log_info "Indexing ${total} chunk(s) with \"${model}\""
   fi

   local sqlfile
   local offset
   local slice

   r_make_tmp
   sqlfile="${RVAL}"

   offset=0
   while [ "${offset}" -lt "${total}" ]
   do
      slice="`printf '%s' "${rows}" | jq -c ".[${offset}:$(( offset + batch ))]"`"
      search::embed::store_batch "${slice}" "${model}" "${url}" "${sqlfile}"
      offset=$(( offset + batch ))
   done

   if [ -s "${sqlfile}" ]
   then
      sqlite3 "${dbpath}" < "${sqlfile}" || fail "Could not store vectors"
   fi
   exekutor rm -f "${sqlfile}"

   embedded="`sqlite3 "${dbpath}" "SELECT count(*) FROM chunk_vectors WHERE model = '${esc_model}';"`"

   if ! search::vec::ensure "${dbpath}"
   then
      log_info "sqlite-vec extension not available; vector index not built"
   fi

   log_verbose "Stored ${embedded} vector(s) for \"${model}\" in \"${dbpath}\""

   log_info "Indexed ${total} chunk(s)"
}


###
###  MAIN
###
search::embed::main()
{
   log_entry "search::embed::main" "$@"

   search::embed::do "$@"
}
