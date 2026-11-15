#!/bin/bash
# p33-secvid-td.sh: tools/p32-secvid-td.sh with p33 outputs (up/td-p33-td-<TDC>.json; the 1577 build was saved as up/td-p33-suite.json; logs/p33/suite-td) and the td commit in TDC (default cfb6c77e), the suite td as P3.1 used it (td + secvid-gst
# + tee-protmem/TA, the p30 "user2" recipe) on the p32 lease (PKVM_LEASE):
# step 4 of tools/p28-setup.sh (GStreamer and optee_examples forks at
# secvid/v1, vm-p27-gst.sh, vm-p27-secvid.sh), then p30-builds.sh user2 with
# uapi headers from p32/evk2 (pkvm-p25/smmu is not on this lease; same
# include/uapi/linux/tee.h and dma-heap.h). Fresh FPs; upload to up/td-p33-suite.json.
set -euo pipefail
E=/home/tyler/monza/eliza-pkvm; cd $E
VM=tools/vm.sh
GST=da202dab70785f621281c38b0db99a56831806db
OE=91e638f1db49a7fb07d08b9d24b62145f8bd2800
$VM "set -e; mkdir -p /monza/p27
	[ -d /monza/p27/gstreamer ] || git clone -q --depth 50 -b secvid/v1 https://github.com/EmbeddedAndroid/gstreamer.git /monza/p27/gstreamer
	[ -d /monza/p27/optee_examples ] || git clone -q --depth 50 -b secvid/v1 https://github.com/EmbeddedAndroid/optee_examples.git /monza/p27/optee_examples
	test \$(git -C /monza/p27/gstreamer rev-parse HEAD) = $GST
	test \$(git -C /monza/p27/optee_examples rev-parse HEAD) = $OE
	echo forks-ok"
tar -cf - tools/vm-p27-gst.sh tools/vm-p27-secvid.sh tools/vm-p27-user.sh tools/vm-p26-user.sh | $VM 'tar -C /monza/evk -xf -'
$VM 'test -s /monza/p27/gst-v1.tar' ||
	$VM 'cd /monza/evk && bash tools/vm-p27-gst.sh /monza/p27/gstreamer /monza/p27/gst-v1.tar v1 > /monza/p27/gst-v1.log 2>&1; tail -1 /monza/p27/gst-v1.log' | grep -q GST-DONE
$VM 'test -s /monza/p27/optee-tadk.tar' ||
	git -C wt-p22-optee archive --format=tar 794156c78 | $VM 'cat > /monza/p27/optee-tadk.tar'
$VM 'test -s /monza/p27/secvid-v1.tar' ||
	$VM 'cd /monza/evk && bash tools/vm-p27-secvid.sh /monza/p27/optee-tadk.tar /monza/p27/gst-prefix/v1 /monza/p27/secvid-v1.tar > /monza/p27/secvid-v1.log 2>&1; tail -1 /monza/p27/secvid-v1.log' | grep -q SECVID-DONE
P=$(tar tf /home/tyler/monza/eliza-evk-lava/xfer/td-48551f14.tar | awk -F/ 'NF >= 3 && $3 != "" { print $1 "/" $2 "/" ($2 == "linux" ? $3 : "") }' | sed 's|/$||' | sort -u)
P="$P automated/linux/tee-shm-reclaim automated/linux/pkvm-protected-guest automated/linux/tee-protmem automated/linux/iris-secure automated/linux/secvid-gst"
TDC=${TDC:-cfb6c77e}
H=td-$(git -C wt-td rev-parse --short=8 $TDC)
git -C wt-td archive --format=tar -o $E/xfer/$H.tar $TDC $P
U1=$(bash /home/tyler/monza/qcom-dev/tools/qcd-fp.sh eliza $E/out $E/wt-td)
echo "p33 suite td stage 1: $H + secvid-gst (gst-v1, secvid-v1; as p30 user2)" >> out/$U1/meta.txt
tar -cf - xfer/$H.tar | $VM 'tar -C /monza/evk -xf -'
$VM "cd /monza/evk && bash tools/vm-p27-user.sh /monza/evk/xfer/$H.tar $U1 /monza/p27/gst-v1.tar /monza/p27/secvid-v1.tar > out-$U1.log 2>&1; tail -1 out-$U1.log" | grep -q USER-DONE || { $VM "tail -30 /monza/evk/out-$U1.log" >&2; exit 1; }
$VM "cat /monza/evk/out/$U1/sources.txt /monza/evk/out/$U1/SHA256SUMS" > out/$U1/sources.txt
U=$(bash /home/tyler/monza/qcom-dev/tools/qcd-fp.sh eliza $E/out $E/wt-td)
echo "p33 suite td: $U1 tarball ($H + secvid-gst) + tee-protmem/TA (vm-p26-user.sh, uapi p32/evk2; as p30 user2)" >> out/$U/meta.txt
T=/monza/evk/xfer/$H-$U.tar
$VM "cp /monza/evk/xfer/$H.tar $T && cd /monza/evk && bash tools/vm-p26-user.sh $T $U p32/evk2 /monza/p27/optee-tadk.tar > out-$U.log 2>&1; tail -1 out-$U.log" | grep -q USER-DONE || { $VM "tail -30 /monza/evk/out-$U.log" >&2; exit 1; }
$VM "cat /monza/evk/out/$U/sources.txt /monza/evk/out/$U/SHA256SUMS" > out/$U/sources.txt
umask 077
python3 tools/cup.py $T 43200 > up/td-p33-$H.json; grep -q "\"put_rc\": 0" up/td-p33-$H.json
rm -f xfer/$H.tar
echo "$U1 $U $T" > logs/p33/suite-td
echo P33-SECVID-TD-DONE
