#!/bin/bash
# p34-td.sh: the P3.4 td on the lease (PKVM_LEASE, set up by vm-setup-p26.sh
# and one run of tools/p33-secvid-td.sh, which leaves /monza/p27 with the
# GStreamer build, the optee_examples fork and optee-tadk.tar):
#   1. GStreamer at secvid/perf (secvid/v1 da202dab + "v4l2: dmaheappool:
#      give the frames the driver's layout meta", patches/p34/0001-v4l2-*) built
#      with tools/vm-p27-gst.sh (label perf) into gst-perf.tar; optee_examples
#      at secvid/perf (secvid/v1 91e638f1 + "secvid: secvidsrc: add a loops
#      property", patches/p34/0001-secvid-*.patch applied if missing), built
#      with tools/vm-p27-secvid.sh against it into secvid-perf2.tar;
#   2. td TDC (default pkvm-p34-tests HEAD) with secvid-perf, stage 1 as
#      tools/vm-p27-user.sh (secvid-gst trees on secvid-perf.tar), stage 2
#      tools/vm-p26-user.sh (tee-protmem, uapi p32/evk2), stage 3
#      tools/vm-p34-user.sh (secvid-perf clips); a fresh QCDFP per stage;
#   3. upload to up/td-p34-<td>.json. Prints the user FPs.
set -euo pipefail
E=/home/tyler/monza/eliza-pkvm; cd $E
VM=tools/vm.sh
TDC=${TDC:-$(git -C wt-td rev-parse --short=8 pkvm-p34-tests)}
H=td-$(git -C wt-td rev-parse --short=8 $TDC)
tar -cf - tools/vm-p27-secvid.sh tools/vm-p27-user.sh tools/vm-p26-user.sh tools/vm-p34-user.sh | $VM 'tar -C /monza/evk -xf -'
if $VM 'cd /monza/p27/optee_examples && git log --oneline -1' | grep -qv "add a loops property"; then
	cat patches/p34/0001-secvid-secvidsrc-add-a-loops-property.patch | $VM 'cd /monza/p27/optee_examples && git checkout -q -B secvid/perf 91e638f1db49a7fb07d08b9d24b62145f8bd2800 && git -c user.name="Tyler Baker" -c user.email=tyler.baker@oss.qualcomm.com am -q'
fi
$VM 'cd /monza/p27/optee_examples && git log --oneline -2'
if $VM 'cd /monza/p27/gstreamer && git log --oneline -1' | grep -qv "give the frames the driver.s layout meta"; then
	cat patches/p34/0001-v4l2-dmaheappool-give-the-frames-the-driver-s-layout-meta.patch | $VM 'cd /monza/p27/gstreamer && git checkout -q -B secvid/perf da202dab70785f621281c38b0db99a56831806db && git -c user.name="Tyler Baker" -c user.email=tyler.baker@oss.qualcomm.com am -q'
fi
$VM 'cd /monza/p27/gstreamer && git log --oneline -2'
tar -cf - tools/vm-p27-gst.sh | $VM 'tar -C /monza/evk -xf -'
# a cached tar is reused only when it was built from the current fork HEAD
$VM 'cd /monza/p27; h=$(git -C gstreamer rev-parse HEAD); [ "$(cat gst-perf.commit 2>/dev/null)" = "$h" ] || rm -f gst-perf.tar secvid-perf2.tar; h2=$(git -C optee_examples rev-parse HEAD); [ "$(cat secvid-perf2.commit 2>/dev/null)" = "$h2" ] || rm -f secvid-perf2.tar'
$VM 'test -s /monza/p27/gst-perf.tar' ||
	$VM 'cd /monza/evk && bash tools/vm-p27-gst.sh /monza/p27/gstreamer /monza/p27/gst-perf.tar perf > /monza/p27/gst-perf.log 2>&1; tail -1 /monza/p27/gst-perf.log' | grep -q GST-DONE
$VM 'test -s /monza/p27/secvid-perf2.tar' ||
	$VM 'cd /monza/evk && bash tools/vm-p27-secvid.sh /monza/p27/optee-tadk.tar /monza/p27/gst-prefix/perf /monza/p27/secvid-perf2.tar > /monza/p27/secvid-perf2.log 2>&1; tail -1 /monza/p27/secvid-perf2.log' | grep -q SECVID-DONE
P=$(tar tf /home/tyler/monza/eliza-evk-lava/xfer/td-48551f14.tar | awk -F/ 'NF >= 3 && $3 != "" { print $1 "/" $2 "/" ($2 == "linux" ? $3 : "") }' | sed 's|/$||' | sort -u)
P="$P automated/linux/tee-shm-reclaim automated/linux/pkvm-protected-guest automated/linux/tee-protmem automated/linux/iris-secure automated/linux/secvid-gst automated/linux/secvid-perf"
git -C wt-td archive --format=tar -o $E/xfer/$H.tar $TDC $P
tar -cf - xfer/$H.tar | $VM 'tar -C /monza/evk -xf -'
rm -f xfer/$H.tar
U1=$(bash /home/tyler/monza/qcom-dev/tools/qcd-fp.sh eliza $E/out $E/wt-td)
echo "p34 td stage 1: $H + secvid-gst trees (gst-perf = secvid/v1 + video meta fix, secvid-perf2 = secvid/v1 + loops)" >> out/$U1/meta.txt
$VM "cd /monza/evk && bash tools/vm-p27-user.sh /monza/evk/xfer/$H.tar $U1 /monza/p27/gst-perf.tar /monza/p27/secvid-perf2.tar > out-$U1.log 2>&1; tail -1 out-$U1.log" | grep -q USER-DONE || { $VM "tail -30 /monza/evk/out-$U1.log" >&2; exit 1; }
$VM "cat /monza/evk/out/$U1/sources.txt /monza/evk/out/$U1/SHA256SUMS" > out/$U1/sources.txt
U2=$(bash /home/tyler/monza/qcom-dev/tools/qcd-fp.sh eliza $E/out $E/wt-td)
echo "p34 td stage 2: $U1 + tee-protmem/TA (vm-p26-user.sh, uapi p32/evk2)" >> out/$U2/meta.txt
$VM "cd /monza/evk && bash tools/vm-p26-user.sh /monza/evk/xfer/$H.tar $U2 p32/evk2 /monza/p27/optee-tadk.tar > out-$U2.log 2>&1; tail -1 out-$U2.log" | grep -q USER-DONE || { $VM "tail -30 /monza/evk/out-$U2.log" >&2; exit 1; }
$VM "cat /monza/evk/out/$U2/sources.txt /monza/evk/out/$U2/SHA256SUMS" > out/$U2/sources.txt
U=$(bash /home/tyler/monza/qcom-dev/tools/qcd-fp.sh eliza $E/out $E/wt-td)
echo "p34 td: $U2 + secvid-perf clips (vm-p34-user.sh)" >> out/$U/meta.txt
T=/monza/evk/xfer/$H-$U.tar
$VM "cp /monza/evk/xfer/$H.tar $T && cd /monza/evk && bash tools/vm-p34-user.sh $T $U p32/evk2 > out-$U.log 2>&1; tail -1 out-$U.log" | grep -q USER-DONE || { $VM "tail -30 /monza/evk/out-$U.log" >&2; exit 1; }
$VM "cat /monza/evk/out/$U/sources.txt /monza/evk/out/$U/SHA256SUMS" > out/$U/sources.txt
umask 077
python3 tools/cup.py $T 43200 > up/td-p34-$H.json; grep -q '"put_rc": 0' up/td-p34-$H.json
echo "$U1 $U2 $U $T" > logs/p34/td
echo "P34-TD-DONE $U"
