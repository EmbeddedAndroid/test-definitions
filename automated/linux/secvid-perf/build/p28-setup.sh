#!/bin/bash
# p28-setup.sh: provision a fresh arm64 CIL lease (PKVM_LEASE, from
# tools/request-lease-arm64.sh) for the p28 builds, from checked-in inputs.
#   1. tools/vm-setup-p26.sh: docker monza-build:2, Arm GNU 14.3, kernel
#      config, rootfs 675, health-check package, linux-next base;
#   2. the firmware sources the fw builds fetch (tools/vm-setup.sh layout:
#      /monza/evk/xfer bundles of TF-A, OP-TEE, U-Boot, Linux branches);
#   3. linux pkvm-p25/smmu 0234e1ec1 (xfer/lb-p28.bundle on next-20261103);
#   4. the p27 user inputs, unchanged: the GStreamer and optee_examples forks
#      at the pushed secvid/v1 commits (depth 50 into /monza/p27), the
#      GStreamer tree (tools/vm-p27-gst.sh, label v1) and the secvid tree
#      (tools/vm-p27-secvid.sh) against the TA dev kit of the p27 firmware
#      OP-TEE (pkvm-p25/optee 794156c78), so the user build differs from
#      p27's QCDFP-261113-1404 only by its fingerprint.
# Idempotent: rerun after a lost step.
set -euo pipefail
E=/home/tyler/monza/eliza-pkvm; cd $E
VM=tools/vm.sh
GST=da202dab70785f621281c38b0db99a56831806db
OE=91e638f1db49a7fb07d08b9d24b62145f8bd2800
OPTEE_TADK=794156c78
bash tools/vm-setup-p26.sh
bash tools/p28-fw-src.sh
tar -cf - xfer/lb-p28.bundle | $VM 'tar -C /monza/evk -xf -'
$VM 'git -C /monza/evk/linux.git fetch -q /monza/evk/xfer/lb-p28.bundle "+pkvm-p25/smmu:refs/heads/pkvm-p25/smmu" &&
	test $(git -C /monza/evk/linux.git rev-parse pkvm-p25/smmu) = 0234e1ec1172e775f42ab6f3de33dca74cd0c7ba && echo linux-ok'
$VM "set -e; mkdir -p /monza/p27
	[ -d /monza/p27/gstreamer ] || git clone -q --depth 50 -b secvid/v1 https://github.com/EmbeddedAndroid/gstreamer.git /monza/p27/gstreamer
	[ -d /monza/p27/optee_examples ] || git clone -q --depth 50 -b secvid/v1 https://github.com/EmbeddedAndroid/optee_examples.git /monza/p27/optee_examples
	test \$(git -C /monza/p27/gstreamer rev-parse HEAD) = $GST
	test \$(git -C /monza/p27/optee_examples rev-parse HEAD) = $OE
	echo forks-ok"
tar -cf - tools/vm-p27-gst.sh tools/vm-p27-secvid.sh tools/vm-p27-user.sh | $VM 'tar -C /monza/evk -xf -'
$VM 'test -s /monza/p27/gst-v1.tar' ||
	$VM 'cd /monza/evk && bash tools/vm-p27-gst.sh /monza/p27/gstreamer /monza/p27/gst-v1.tar v1 > /monza/p27/gst-v1.log 2>&1; tail -1 /monza/p27/gst-v1.log' | grep -q GST-DONE
$VM 'test -s /monza/p27/optee-tadk.tar' ||
	git -C wt-p22-optee archive --format=tar $OPTEE_TADK | $VM 'cat > /monza/p27/optee-tadk.tar'
$VM 'test -s /monza/p27/secvid-v1.tar' ||
	$VM 'cd /monza/evk && bash tools/vm-p27-secvid.sh /monza/p27/optee-tadk.tar /monza/p27/gst-prefix/v1 /monza/p27/secvid-v1.tar > /monza/p27/secvid-v1.log 2>&1; tail -1 /monza/p27/secvid-v1.log' | grep -q SECVID-DONE
echo P28-SETUP-DONE
