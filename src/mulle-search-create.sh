# shellcheck shell=bash


MULLE__SEARCH_CREATE_SH="included"


if [ -z "${MULLE__SEARCH_ADD_SH}" ]
then
   . "${MULLE__SEARCH_LIBEXEC_DIR}/mulle-search-add.sh"
fi


search::create::usage()
{
   [ "$#" -ne 0 ] && log_error "$*"

   include "usage"

   cat <<EOF >&2
Usage:
   ${MULLE_USAGE_NAME} create [options]

   Create an empty shared search database. This does not read or add any
   files; use "add" for that.

Options:
   --db <path>        : database path (default: ~/.mulle/var/docsearch/index.db)
   --force            : replace an existing database
EOF
   exit 1
}


search::create::main()
{
   log_entry "search::create::main" "$@"

   local dbpath
   local force="${MULLE_FLAG_MAGNUM_FORCE:-NO}"

   while [ "$#" -ne 0 ]
   do
      case "$1" in
         --db)
            [ "$#" -eq 1 ] && search::create::usage "Missing argument to \"$1\""
            shift
            dbpath="$1"
         ;;

         -f|--force)
            force="YES"
         ;;

         -h*|--help|help)
            search::create::usage
         ;;

         --)
            shift
            break
         ;;

         -*)
            search::create::usage "Unknown option \"$1\""
         ;;

         *)
            search::create::usage "Unexpected argument \"$1\""
         ;;
      esac

      shift
   done

   [ "$#" -ne 0 ] && search::create::usage "Unexpected argument \"$1\""

   if [ -z "${dbpath}" ]
   then
      search::default_db_path
      dbpath="${RVAL}"
   fi

   if ! command -v sqlite3 >/dev/null 2>&1
   then
      fail "sqlite3 not found in PATH"
   fi

   if [ -e "${dbpath}" ]
   then
      if [ "${force}" != "YES" ]
      then
         fail "Search database \"${dbpath}\" already exists. Use --force to replace it."
      fi

      exekutor rm -f "${dbpath}" "${dbpath}-wal" "${dbpath}-shm"
   fi

   r_mkdir_parent_if_missing "${dbpath}"

   search::add::create_schema "${dbpath}"
   log_info "Created \"${dbpath}\""
}
