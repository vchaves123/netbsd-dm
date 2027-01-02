#!/bin/sh
# probe.sh t_x.sh [env...]: run on the second machine
export PATH=/sbin:/usr/sbin:/bin:/usr/bin
export MAKEOBJDIRPREFIX=/dmtest/obj5b NETBSDSRCDIR=/dmtest/step5b/src
export LIB=${LIB:-/dmtest/step5b/tests} WORK=${WORK:-/dmtest/step5b/work}
t=$1; shift
env "$@" sh "$t"
