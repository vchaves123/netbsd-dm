# driver.sh: what is under test, and is it really that?  Sourced by the
# environments of the tests.
#
# The driver, lvm, dmsetup and their library are taken from the object
# directory, so that nothing has to be installed, and so that it is not the
# installed ones that get tested.  All functions say what is wrong.

SRC=${NETBSDSRCDIR:-/usr/src}
OBJ=${MAKEOBJDIRPREFIX:-/usr/obj}$SRC

KMOD=$OBJ/sys/modules/dm/dm.kmod
RUMPLIB=$OBJ/sys/rump/dev/lib/libdm/librumpdev_dm.so
LIBDM=$OBJ/external/gpl2/lvm2/lib/libdevmapper
TOOLS=$OBJ/external/gpl2/lvm2/sbin

export LD_LIBRARY_PATH="$LIBDM"

# up_to_date <product> <source>...: it exists, and nobody changed the sources
# after it was built, or put other ones there, however old these are.
up_to_date()
{
	local product="$1" newer

	shift
	[ -s "$product" ] || { echo "$product was not built"; return 1; }
	newer=$(find "$@" -type f \( -name '*.[ch]' -o -name 'Makefile*' \) \
	    \( -newer "$product" -o -cnewer "$product" \)) || {
		echo "cannot look for changes in $*"
		return 1
	}
	[ -z "$newer" ] || {
		echo "$(echo "$newer" | head -1) has changed since $product was built"
		return 1
	}
}

# The assertions of the driver only do something if it was built with DIAGNOSTIC.
module_has_assertions()
{
	nm "$KMOD" 2>/dev/null | grep -q kern_assert
}

# The checksum of every file that goes into what is under test, to find out
# afterwards whether it was what should have been tested.
sources()
{
	(cd "$SRC" && find sys/dev/dm sys/modules/dm sys/rump/dev/lib/libdm \
	    external/gpl2/lvm2 -type f | LC_ALL=C sort | xargs cksum)
}

module_up_to_date()
{
	up_to_date "$KMOD" "$SRC/sys/dev/dm" "$SRC/sys/modules/dm"
}

rump_up_to_date()
{
	up_to_date "$RUMPLIB" "$SRC/sys/dev/dm" "$SRC/sys/rump/dev/lib/libdm"
}

tools_up_to_date()
{
	local dist="$SRC/external/gpl2/lvm2/dist"

	up_to_date "$LIBDM/libdevmapper.so.1.0" "$dist/libdm" &&
	    up_to_date "$TOOLS/dmsetup/dmsetup" "$dist/tools/dmsetup.c" &&
	    up_to_date "$TOOLS/lvm/lvm" "$dist/tools" "$dist/lib"
}

# use_tools <directory>: put them there, for PATH.
use_tools()
{
	local tool

	for tool in dmsetup lvm; do
		ln -s "$TOOLS/$tool/$tool" "$1/$tool" || return 1
		ldd "$1/$tool" | grep -q "=> $LIBDM/libdevmapper" || {
			echo "$tool does not use the library in $LIBDM"
			return 1
		}
	done
}

# There is no way to ask the kernel which file a module came from, so the only
# way to know is to load it.
load_module()
{
	if modstat | awk '$1 == "dm" { found = 1 } END { exit !found }'; then
		modunload dm || {
			echo "dm is in use: $(dmsetup ls)"
			return 1
		}
	fi
	modload "$KMOD" || { echo "cannot load $KMOD"; return 1; }
}
