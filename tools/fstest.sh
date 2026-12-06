#!/bin/sh
# File system test on a wedge over free space after the last MBR partition.
# Nothing outside the wedge is written; there is no disklabel write.
# Runs on the NAS under NetBSD; copy it into the NFS root (e.g. /var/tmp).
# Usage: fstest.sh new | check
START=488378368		# 1 MiB aligned, after the extended partition (ends 488376352)
SIZE=6553600		# 3200 MiB, ends before the raw test region at 495001600
mknod /tmp/rwd0c c 11 2 2>/dev/null
dkctl /tmp/rwd0c addwedge fstest $START $SIZE ffs
dk=$(dkctl /tmp/rwd0c listwedges | sed -n 's/^\(dk[0-9]*\): fstest.*/\1/p')
echo "wedge: $dk"
[ -n "$dk" ] || exit 1
u=${dk#dk}
mknod /tmp/r$dk c 168 $u 2>/dev/null
mknod /tmp/$dk b 168 $u 2>/dev/null
dkctl /tmp/r$dk getwedgeinfo
sums() {
	# sort(1) reads stdin through /dev/stdin, which this root lacks.
	(cd /mnt && find . -type f > /tmp/files && sort -o /tmp/files /tmp/files &&
	    xargs cksum < /tmp/files) > $1
	wc -l < $1
}
case $1 in
new)
	newfs -O 2 /tmp/r$dk || exit 1
	mount_ffs /tmp/$dk /mnt || exit 1
	time cp /var/tmp/pat.bin /mnt/
	mkdir /mnt/bin
	time sh -c '(cd /usr/bin && tar -cf - .) | (cd /mnt/bin && tar -xpf -)'
	df -k /mnt
	sync
	umount /mnt
	fsck_ffs -f -n /tmp/r$dk
	mount_ffs -o ro /tmp/$dk /mnt
	sums /var/tmp/sums.new
	time dd if=/mnt/pat.bin of=/dev/null bs=64k
	umount /mnt
	;;
check)
	fsck_ffs -f -n /tmp/r$dk
	mount_ffs -o ro /tmp/$dk /mnt
	sums /var/tmp/sums.check
	umount /mnt
	;;
esac
echo FSTEST-END
