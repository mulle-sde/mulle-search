# shellcheck shell=bash


MULLE__SEARCH_LOCATE_SH="included"


if [ -z "${MULLE__SEARCH_COMMON_SH}" ]
then
   . "${MULLE__SEARCH_LIBEXEC_DIR}/mulle-search-common.sh"
fi


search::locate::usage()
{
   [ "$#" -ne 0 ] && log_error "$*"

   cat <<EOF >&2
Usage:
   ${MULLE_USAGE_NAME} locate [options] <selector>

   Resolve a selector from search output to the file:

      howto:<id>              e.g. howto:MulleAudio/debugger/mulle-audio
      api:<id>                e.g. api:mulle-core
      docs:<source>:<path>    e.g. docs:mulle-core:asset/dox/intro.md
      source:<source>:<path>  e.g. source:mulle-core:src/foo.c

   Prints the absolute path on stdout. Exits non-zero if there is no match.

Options:
   --db <path>     : database path (default: ~/.mulle/var/docsearch/index.db)
EOF
   exit 1
}


search::locate::escape()
{
   printf '%s' "$1" | sed "s/'/''/g"
}


search::locate::main()
{
   log_entry "search::locate::main" "$@"

   local dbpath
   local selector
   local kind
   local rest
   local source
   local ref
   local esc_source
   local esc_ref
   local has_visibility
   local has_repo
   local source_expr
   local path
   local sql

   while [ "$#" -ne 0 ]
   do
      case "$1" in
         --db)
            [ "$#" -eq 1 ] && search::locate::usage "Missing argument to \"$1\""
            shift
            dbpath="$1"
         ;;

         -h*|--help|help)
            search::locate::usage
         ;;

         --)
            shift
            break
         ;;

         -*)
            search::locate::usage "Unknown option \"$1\""
         ;;

         *)
            break
         ;;
      esac

      shift
   done

   [ "$#" -eq 1 ] || search::locate::usage "Missing selector"
   selector="$1"

   kind="${selector%%:*}"
   rest="${selector#*:}"
   [ "${kind}" != "${selector}" ] || search::locate::usage "Selector needs a kind prefix"

   case "${kind}" in
      howto|api|docs|source)
      ;;

      *)
         search::locate::usage "Unknown selector kind \"${kind}\""
      ;;
   esac

   source=""
   ref="${rest}"
   if [ "${kind}" = "docs" -o "${kind}" = "source" ]
   then
      case "${rest}" in
         *:*)
            source="${rest%%:*}"
            ref="${rest#*:}"
         ;;
      esac

      [ -n "${ref}" ] || search::locate::usage "Missing path in selector"
   fi

   if [ -z "${dbpath}" ]
   then
      search::default_db_path
      dbpath="${RVAL}"
   fi

   if [ ! -f "${dbpath}" ]
   then
      fail "Search database \"${dbpath}\" does not exist"
   fi

   has_visibility="`sqlite3 "${dbpath}" \
      "SELECT count(*) FROM pragma_table_info('sources') WHERE name = 'visibility';" 2>/dev/null`"
   has_repo="`sqlite3 "${dbpath}" \
      "SELECT count(*) FROM pragma_table_info('sources') WHERE name = 'repo';" 2>/dev/null`"

   if [ "${has_visibility}" = "1" ]
   then
      source_expr="CASE
         WHEN s.visibility = 'global' THEN 'global'
         ELSE COALESCE(NULLIF(s.repo, ''), s.name) END"
   elif [ "${has_repo}" = "1" ]
   then
      source_expr="COALESCE(NULLIF(s.repo, ''), s.name)"
   else
      source_expr="s.name"
   fi

   esc_source="`search::locate::escape "${source}"`"
   esc_ref="`search::locate::escape "${ref}"`"

   if [ "${kind}" = "source" ]
   then
      sql="SELECT s.root
             FROM sources s
            WHERE ${source_expr} = '${esc_source}'
            ORDER BY s.id
            LIMIT 1;"

      path="`sqlite3 -noheader "${dbpath}" "${sql}"`"
      [ -n "${path}" ] || fail "No source matches \"${selector}\""

      r_filepath_concat "${path}" "${ref}"
      printf '%s\n' "${RVAL}"
      return 0
   fi

   case "${kind}" in
      howto)
         kind="howto"
      ;;

      api)
         kind="api"
      ;;

      docs)
         kind="dox"
      ;;
   esac

   sql="SELECT l.origin
           FROM docs d
           JOIN locations l ON l.doc_id = d.id
           JOIN sources s ON s.id = l.source_id
          WHERE d.kind = '${kind}'
            AND l.relpath = '${esc_ref}'"

   if [ -n "${source}" ]
   then
      sql="${sql}
            AND ${source_expr} = '${esc_source}'"
   fi

   sql="${sql}
          ORDER BY l.id
          LIMIT 1;"

   path="`sqlite3 -noheader "${dbpath}" "${sql}"`"
   [ -n "${path}" ] || fail "No searchable document matches \"${selector}\""

   printf '%s\n' "${path}"
}
