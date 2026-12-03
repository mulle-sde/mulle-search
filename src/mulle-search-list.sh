# shellcheck shell=bash


MULLE__SEARCH_LIST_SH="included"


if [ -z "${MULLE__SEARCH_COMMON_SH}" ]
then
   . "${MULLE__SEARCH_LIBEXEC_DIR}/mulle-search-common.sh"
fi


search::list::usage()
{
   [ "$#" -ne 0 ] && log_error "$*"

   include "usage"

   cat <<EOF >&2
Usage:
   ${MULLE_USAGE_NAME} list [options]

   List selectors for the documents in the search database. Selectors can be passed to
   "${MULLE_USAGE_NAME} locate".

Options:
   --db <path>     : database path (default: ~/.mulle/var/docsearch/index.db)
   --kind <kind>   : only howto, api, or docs (repeatable)
EOF
   exit 1
}


search::list::do()
{
   log_entry "search::list::do" "$@"

   local dbpath=""
   local dbkind
   local has_visibility
   local kind_filter=""
   local source_expr
   local sql
   local where=""

   while [ "$#" -ne 0 ]
   do
      case "$1" in
         -h*|--help|help)
            search::list::usage
         ;;

         --db)
            [ "$#" -eq 1 ] && search::list::usage "Missing argument to \"$1\""
            shift
            dbpath="$1"
         ;;

         --kind)
            [ "$#" -eq 1 ] && search::list::usage "Missing argument to \"$1\""
            shift
            case "$1" in
               howto)
                  dbkind="howto"
               ;;

               api)
                  dbkind="api"
               ;;

               docs|dox)
                  dbkind="dox"
               ;;

               *)
                  search::list::usage "Unknown kind \"$1\""
               ;;
            esac
            kind_filter="${kind_filter}${kind_filter:+,}'${dbkind}'"
         ;;

         --)
            shift
            break
         ;;

         -*)
            search::list::usage "Unknown option \"$1\""
         ;;

         *)
            search::list::usage "Unexpected argument \"$1\""
         ;;
      esac

      shift
   done

   [ "$#" -ne 0 ] && search::list::usage "Unexpected argument \"$1\""

   if [ -z "${dbpath}" ]
   then
      search::default_db_path
      dbpath="${RVAL}"
   fi

   if [ ! -f "${dbpath}" ]
   then
      fail "Search database \"${dbpath}\" does not exist"
   fi

   if ! command -v sqlite3 >/dev/null 2>&1
   then
      fail "sqlite3 not found in PATH"
   fi

   if [ -n "${kind_filter}" ]
   then
      where="WHERE d.kind IN (${kind_filter})"
   fi

   has_visibility="`sqlite3 "${dbpath}" \
      "SELECT count(*) FROM pragma_table_info('sources') WHERE name = 'visibility';" 2>/dev/null`"
   if [ "${has_visibility}" = "1" ]
   then
      source_expr="CASE
         WHEN s.visibility = 'global' THEN 'global'
         ELSE COALESCE(NULLIF(s.repo, ''), s.name) END"
   else
      source_expr="COALESCE(NULLIF(s.repo, ''), s.name)"
   fi

   sql="SELECT d.kind || char(31) ||
               COALESCE(${source_expr}, '') || char(31) ||
               COALESCE(l.relpath, '') || char(31) ||
               COALESCE(d.title, '')
          FROM docs d
          JOIN locations l ON l.doc_id = d.id
          JOIN sources s ON s.id = l.source_id
          ${where}"

   sqlite3 -cmd ".mode list" "${dbpath}" "${sql}" \
      | awk -F'\x1f' '
         {
            kind = $1;
            source = $2;
            relpath = $3;
            title = $4;

            if (kind == "dox")
               kind = "docs";
            if (source == "")
               source = "unknown";

            if (relpath != "")
               label = relpath;
            else
               label = title;
            if (label == "")
               label = "(untitled)";

            if (kind == "howto")
               selector = "howto:" label;
            else if (kind == "api")
               selector = "api:" label;
            else if (kind == "docs")
               selector = "docs:" source ":" label;
            else
               selector = kind ":" source ":" label;

            print selector;
         }' \
      | LC_ALL=C sort -u
}


search::list::main()
{
   log_entry "search::list::main" "$@"

   search::list::do "$@"
}
