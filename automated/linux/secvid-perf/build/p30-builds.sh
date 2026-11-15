#!/bin/bash
# p30-builds.sh [steps]: the p30 upstream-series retest inputs on the lease
# (PKVM_LEASE), each with a fresh QCDFP. Same kernel sources, cmdlines and
# user recipes as the fw QCDFP-261111-1301 reference runs; only the firmware
# changes. Steps (default: setup fw user user2 V RC4 RCC4 K):
#   setup  tools/p28-setup.sh inputs (vm-setup-p26.sh, gst + secvid trees
#          against the 794156c78 TA dev kit), the p30 firmware sources
#          (tools/p30-fw-src.sh) and the Linux branches (xfer/p30/linux.bundle)
#   fw     tools/p30-fw.sh main
#   user   p26c user: td 31f02663 (wt-td pkvm-p26c-tests) + tee-protmem,
#          protmem-cycle, TA (as QCDFP-261114-1516) -> up/td-p30.json
#   user3  user with td ccd4d16a (tee-protmem-race) -> up/td-p30-3.json
#   user2  p28 user2: td cfb6c77e + secvid-gst + tee-protmem/TA (as
#          QCDFP-261113-1420) -> up/td-p30-2.json
#   V      p26c/v3 4eaf35b885a6 (as 1504), RC4 p26c/rc2 fb17c5598093 cma=384M
#          (as 1519), RCC4 p26c/rc2-ctl c483faf7a8ec cma=384M (as 1520),
#   K      pkvm-p25/smmu 0234e1ec1 (as 1413)
# FPs to logs/p30/{fwfp-main,ufp,ufp2,kfp-*}.
set -euo pipefail
E=/home/tyler/monza/eliza-pkvm; cd $E
VM=tools/vm.sh
mkdir -p logs/p30
mktd() {	# mktd <td commit>: xfer/td-<short>.tar with the mk-td.sh paths
	local H=$(git -C wt-td rev-parse --short=8 $1)
	local P=$(tar tf /home/tyler/monza/eliza-evk-lava/xfer/td-48551f14.tar | awk -F/ 'NF >= 3 && $3 != "" { print $1 "/" $2 "/" ($2 == "linux" ? $3 : "") }' | sed 's|/$||' | sort -u)
	P="$P automated/linux/tee-shm-reclaim automated/linux/pkvm-protected-guest automated/linux/tee-protmem automated/linux/iris-secure automated/linux/secvid-gst"
	git -C wt-td archive --format=tar -o $E/xfer/td-$H.tar $1 $P
	echo td-$H
}
for s in ${*:-setup fw user user2 V RC4 RCC4 K}; do
	case $s in
	setup)
		bash tools/p28-setup.sh
		bash tools/p30-fw-src.sh
		tar -cf - xfer/p30/linux.bundle tools/vm-p26c-user.sh tools/vm-p26-user.sh tools/vm-kernel.sh tools/vm-pkg.sh | $VM 'tar -C /monza/evk -xf -'
		$VM 'G="git -C /monza/evk/linux.git"; $G fetch -q /monza/evk/xfer/p30/linux.bundle "+p26c/v3:refs/heads/p26c/v3" "+p26c/rc2:refs/heads/p26c/rc2" "+p26c/rc2-ctl:refs/heads/p26c/rc2-ctl" "+p26c/n:refs/heads/p26c/n" "+pkvm-p25/smmu:refs/heads/pkvm-p25/smmu"
			for r in p26c/v3 p26c/rc2 p26c/rc2-ctl p26c/n pkvm-p25/smmu; do echo "$r $($G rev-parse --short=13 $r)"; done'
		$VM 'test -s /monza/evk/xfer/optee-794156c78.tar || cp /monza/p27/optee-tadk.tar /monza/evk/xfer/optee-794156c78.tar'
		echo "$(date -u +%T) setup done" ;;
	fw)
		bash tools/p30-fw.sh main ;;
	user)
		H=$(mktd 31f02663)
		U=$(bash /home/tyler/monza/qcom-dev/tools/qcd-fp.sh eliza $E/out $E/wt-td)
		echo "p30 user: td $H + tee-protmem/protmem-cycle/TA, TA dev kit from optee 794156c78 (as QCDFP-261114-1516)" >> out/$U/meta.txt
		tar -cf - xfer/$H.tar | $VM 'tar -C /monza/evk -xf -'
		$VM "cd /monza/evk && bash tools/vm-p26c-user.sh /monza/evk/xfer/$H.tar $U p26c/n /monza/evk/xfer/optee-794156c78.tar > out-$U.log 2>&1; tail -1 out-$U.log" | grep -q USER-DONE || { $VM "tail -30 /monza/evk/out-$U.log" >&2; exit 1; }
		$VM "cat /monza/evk/out/$U/sources.txt /monza/evk/out/$U/SHA256SUMS" > out/$U/sources.txt
		umask 077; python3 tools/cup.py /monza/evk/xfer/$H.tar 172800 > up/td-p30.json; grep -q '"put_rc": 0' up/td-p30.json
		echo $U > logs/p30/ufp
		echo "$(date -u +%T) user $U $H" ;;
	user3)	# the race case (BRIEF Tyler 20:55Z): user with td ccd4d16a -> up/td-p30-3.json
		H=$(mktd ${TD3:-ccd4d16a})
		U=$(bash /home/tyler/monza/qcom-dev/tools/qcd-fp.sh eliza $E/out $E/wt-td)
		echo "p30 user3: td $H (+ tee-protmem-race) + tee-protmem/protmem-cycle/protmem-race/TA, TA dev kit from optee 794156c78" >> out/$U/meta.txt
		tar -cf - xfer/$H.tar tools/vm-p26c-user.sh | $VM 'tar -C /monza/evk -xf -'
		$VM "cd /monza/evk && bash tools/vm-p26c-user.sh /monza/evk/xfer/$H.tar $U p26c/n /monza/evk/xfer/optee-794156c78.tar > out-$U.log 2>&1; tail -1 out-$U.log" | grep -q USER-DONE || { $VM "tail -30 /monza/evk/out-$U.log" >&2; exit 1; }
		$VM "cat /monza/evk/out/$U/sources.txt /monza/evk/out/$U/SHA256SUMS" > out/$U/sources.txt
		umask 077; python3 tools/cup.py /monza/evk/xfer/$H.tar 172800 > up/td-p30-3.json; grep -q '"put_rc": 0' up/td-p30-3.json
		echo $U > logs/p30/ufp3
		echo "$(date -u +%T) user3 $U $H" ;;
	user2)
		H=$(mktd cfb6c77e)
		U1=$(bash /home/tyler/monza/qcom-dev/tools/qcd-fp.sh eliza $E/out $E/wt-td)
		echo "p30 user2 stage 1: td $H + secvid-gst (gst-v1, secvid-v1; as QCDFP-261113-1419)" >> out/$U1/meta.txt
		tar -cf - xfer/$H.tar tools/vm-p27-user.sh | $VM 'tar -C /monza/evk -xf -'
		$VM "cd /monza/evk && bash tools/vm-p27-user.sh /monza/evk/xfer/$H.tar $U1 /monza/p27/gst-v1.tar /monza/p27/secvid-v1.tar > out-$U1.log 2>&1; tail -1 out-$U1.log" | grep -q USER-DONE || { $VM "tail -30 /monza/evk/out-$U1.log" >&2; exit 1; }
		$VM "cat /monza/evk/out/$U1/sources.txt /monza/evk/out/$U1/SHA256SUMS" > out/$U1/sources.txt
		U=$(bash /home/tyler/monza/qcom-dev/tools/qcd-fp.sh eliza $E/out $E/wt-td)
		echo "p30 user2: $U1 tarball ($H + secvid-gst) + tee-protmem/TA (vm-p26-user.sh; as QCDFP-261113-1420)" >> out/$U/meta.txt
		T=/monza/evk/xfer/$H-$U.tar
		$VM "cp /monza/evk/xfer/$H.tar $T && cd /monza/evk && bash tools/vm-p26-user.sh $T $U pkvm-p25/smmu /monza/p27/optee-tadk.tar > out-$U.log 2>&1; tail -1 out-$U.log" | grep -q USER-DONE || { $VM "tail -30 /monza/evk/out-$U.log" >&2; exit 1; }
		$VM "cat /monza/evk/out/$U/sources.txt /monza/evk/out/$U/SHA256SUMS" > out/$U/sources.txt
		umask 077
		python3 tools/cup.py $T 172800 > up/td-p30-2.json; grep -q '"put_rc": 0' up/td-p30-2.json
		echo $U > logs/p30/ufp2
		echo "$(date -u +%T) user2 $U1 $U $T" ;;
	V|RC4|RCC4)
		export KCONFIG_ENABLE="ARM_FFA_TRANSPORT PROC_KCORE NVHE_EL2_DEBUG PTDUMP_DEBUGFS"
		X=kvm-arm.mode=protected
		case $s in V) export REF=p26c/v3 ;; RC4) export REF=p26c/rc2; X="$X cma=384M" ;; RCC4) export REF=p26c/rc2-ctl; X="$X cma=384M" ;; esac
		K=$(PERSIST=p26c bash tools/kbuild.sh "$X") || { echo "kernel $s failed"; exit 1; }
		echo "$K" > logs/p30/kfp-$s
		echo "$(date -u +%T) kernel $s $REF [$X] $K" ;;
	K)
		export REF=pkvm-p25/smmu KCONFIG_ENABLE="ARM_FFA_TRANSPORT PROC_KCORE ARM_SMMU_PKVM"
		K=$(PERSIST=p26 bash tools/kbuild.sh "kvm-arm.mode=protected kvm-arm.iommu_pgt_mem=4M cma=256M") || { echo "kernel K failed"; exit 1; }
		echo $K > logs/p30/kfp-K
		echo "$(date -u +%T) kernel K $REF $K" ;;
	esac
done
echo P30-BUILDS-DONE
