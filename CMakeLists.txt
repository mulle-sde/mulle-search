cmake_minimum_required( VERSION 3.13...99.99)

project( mulle-search VERSION 0.1.1 LANGUAGES NONE)

#
# Primarily used for packaging on Linux
#
# Debian:
#
# ```
# mkdir package
# cd package
# cmake ..
# cpack -G DEB
# ```
#

execute_process( COMMAND ./mulle-search version
                 WORKING_DIRECTORY "${CMAKE_CURRENT_SOURCE_DIR}"
                 OUTPUT_VARIABLE MULLE_SEARCH_VERSION
                 OUTPUT_STRIP_TRAILING_WHITESPACE)
message( STATUS "MULLE_SEARCH_VERSION is ${MULLE_SEARCH_VERSION} according to mulle-search")


set( PROJECT_VERSION "${MULLE_SEARCH_VERSION}")


set( SCRIPTS
mulle-search
)


file( GLOB LIBRARY_SCRIPTS
   "src/*.sh"
)


#
# the chunker is loaded from the libexec directory at runtime, so it has
# to travel with the library scripts
#
file( GLOB LIBRARY_DATA
   "src/*.awk"
)


INSTALL( FILES ${SCRIPTS}
PERMISSIONS OWNER_EXECUTE OWNER_WRITE OWNER_READ
            GROUP_EXECUTE GROUP_READ
            WORLD_EXECUTE WORLD_READ
DESTINATION "bin")


INSTALL( FILES ${LIBRARY_SCRIPTS}
PERMISSIONS OWNER_EXECUTE OWNER_WRITE OWNER_READ
            GROUP_EXECUTE GROUP_READ
            WORLD_EXECUTE WORLD_READ
DESTINATION "libexec/mulle-search")

INSTALL( FILES ${LIBRARY_DATA}
DESTINATION "libexec/mulle-search")


######
#
# must be after CPACK_PACKAGE_VERSION
include( CMakePackage.cmake)
include( CPack)
