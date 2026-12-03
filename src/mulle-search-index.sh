# shellcheck shell=bash


MULLE__SEARCH_INDEX_SH="included"


if [ -z "${MULLE__SEARCH_EMBED_SH}" ]
then
   . "${MULLE__SEARCH_LIBEXEC_DIR}/mulle-search-embed.sh"
fi


search::index::usage()
{
   [ "$#" -ne 0 ] && log_error "$*"

   include "usage"

   cat <<EOF >&2
Usage:
   ${MULLE_USAGE_NAME} index [options]

   Add vectors for chunks that do not have any. This does not read files;
   use "add" first to add documents to the search database.

Options:
   --batch <n>     : chunks per request (default: 32)
   --db <path>     : database path (default: ~/.mulle/var/docsearch/index.db)
   --model <name>  : embedding model (default: nomic-embed-text)
   --rebuild       : drop all existing vectors and recompute
   --url <url>     : Ollama base URL (default: http://localhost:11435)
EOF
   exit 1
}


search::index::main()
{
   log_entry "search::index::main" "$@"

   case "${1:-}" in
      -h*|--help|help)
         search::index::usage
      ;;
   esac

   search::embed::main "$@"
}
