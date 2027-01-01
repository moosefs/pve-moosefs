VERSION=0.4.0
PACKAGE=libpve-storage-custom-moosefs-perl
PKGREL=1

DESTDIR=
PREFIX=/usr
SBINDIR=${PREFIX}/sbin
DOCDIR=${PREFIX}/share/doc/${PACKAGE}
DATADIR=${PREFIX}/share/${PACKAGE}

export PERLDIR=${PREFIX}/share/perl5

SOURCES=MooseFSPlugin.pm

ARCH:=$(shell dpkg --print-architecture)
MFSBDEV_COMMIT=52da729cb63f9cc2bcff6f26ad51fe2d2814b4cf
MFSBDEV_REPO?=https://github.com/Zorlin/moosefs-mfsbdev-patches.git
MFSBDEV_SOURCE?=
MFSBDEV_BUILD=${CURDIR}/.mfsbdev-build
MFSBDEV_BINARY=${MFSBDEV_BUILD}/build/mfsclient/mfsbdev

DEB=${PACKAGE}_${VERSION}-${PKGREL}_${ARCH}.deb

all: deb

.PHONY: dinstall
dinstall: deb
	dpkg -i ${DEB}

.PHONY: install
install:
	install -d ${DESTDIR}${PERLDIR}/PVE/Storage/Custom
	for i in ${SOURCES}; do install -D -m 0644 $$i ${DESTDIR}${PERLDIR}/PVE/Storage/Custom/$$i; done
	install -D -m 0644 pve-moosefs-nbd.conf ${DESTDIR}${PREFIX}/lib/modprobe.d/pve-moosefs-nbd.conf
	install -D -m 0644 pve-moosefs.logrotate ${DESTDIR}/etc/logrotate.d/pve-moosefs
	# Install the patch file
	install -d ${DESTDIR}${DATADIR}
	install -m 0644 pve-moosefs-capacity.patch pve-container-move.patch ${DESTDIR}${DATADIR}/
	install -m 0644 pve-qemu-clone.patch pve-container-clone.patch ${DESTDIR}${DATADIR}/
	install -m 0755 pve-container-patch pve-ui-patch pve-clone-patch ${DESTDIR}${DATADIR}/

.PHONY: deb ${DEB}
deb: ${DEB}
${DEB}: ${MFSBDEV_BINARY}
	rm -rf debian
	mkdir debian
	make DESTDIR=${CURDIR}/debian install
	install -D -s -m 0755 "${MFSBDEV_BINARY}" debian${PREFIX}/libexec/pve-moosefs/mfsbdev
	install -d -m 0755 debian/DEBIAN
	sed -e s/@@VERSION@@/${VERSION}/ -e s/@@PKGRELEASE@@/${PKGREL}/ -e s/@@ARCH@@/${ARCH}/ <control.in >debian/DEBIAN/control
	install -D -m 0644 copyright debian/${DOCDIR}/copyright
	install -m 0644 changelog.Debian debian/${DOCDIR}/
	install -m 0644 triggers conffiles debian/DEBIAN/
	install -m 0755 postinst debian/DEBIAN/
	install -m 0755 prerm debian/DEBIAN/
	gzip -9n debian/${DOCDIR}/changelog.Debian
	dpkg-deb --root-owner-group --build debian
	mv debian.deb ${DEB}
	rm -rf debian
	lintian ${DEB}

${MFSBDEV_BINARY}: Makefile
	rm -rf "${MFSBDEV_BUILD}"
	mkdir -p "${MFSBDEV_BUILD}/source" "${MFSBDEV_BUILD}/build"
	if [ -n "${MFSBDEV_SOURCE}" ]; then \
		git -C "${MFSBDEV_SOURCE}" archive --output="${MFSBDEV_BUILD}/source.tar" ${MFSBDEV_COMMIT}; \
	else \
		git init -q "${MFSBDEV_BUILD}/git" && \
		git -C "${MFSBDEV_BUILD}/git" fetch --depth=1 "${MFSBDEV_REPO}" ${MFSBDEV_COMMIT} && \
		git -C "${MFSBDEV_BUILD}/git" archive --output="${MFSBDEV_BUILD}/source.tar" ${MFSBDEV_COMMIT}; \
	fi
	tar -xf "${MFSBDEV_BUILD}/source.tar" -C "${MFSBDEV_BUILD}/source"
	cd "${MFSBDEV_BUILD}/build" && ../source/configure --disable-all --enable-mfsbdev --disable-shared
	$(MAKE) -C "${MFSBDEV_BUILD}/build"

# Syntax checks only. Needs no Proxmox files or test nodes.
.PHONY: test
test:
	for f in tests/*.sh; do bash -n "$$f" || exit 1; done
	for f in postinst prerm pve-container-patch pve-ui-patch pve-clone-patch; do sh -n "$$f" || exit 1; done

# make test-patches LXC=/path/to/API2/LXC.pm UI=/path/to/pvemanagerlib.js \
#     QEMU=/path/to/QemuServer.pm PVE_LXC=/path/to/PVE/LXC.pm (unmodified files)
# The dashboard capacity test needs node; without it, it is skipped and says so.
.PHONY: test-patches
test-patches:
	@test -n "${LXC}" && test -n "${UI}" && test -n "${QEMU}" && test -n "${PVE_LXC}" || { echo "usage: make test-patches LXC=<API2/LXC.pm> UI=<pvemanagerlib.js> QEMU=<QemuServer.pm> PVE_LXC=<PVE/LXC.pm>"; exit 1; }
	tests/pve-container-patch.sh "${LXC}"
	tests/pve-ui-patch.sh "${UI}"
	tests/pve-clone-patch.sh "${QEMU}" "${PVE_LXC}"

# These test the installed plugin, not this checkout. Run them on a test node.
.PHONY: test-api
test-api:
	perl tests/storage-api.pl
	perl tests/storage-password.pl
	perl tests/bridge-config.pl
	perl -T tests/debug-log.pl

# Creates and removes storages on one socket with different subfolders, and
# checks the plugin refuses them side by side.
# make test-conflict MASTER=<MooseFS master> SUBFOLDER_A=<existing> SUBFOLDER_B=<existing>
.PHONY: test-conflict
test-conflict:
	@test -n "${MASTER}" && test -n "${SUBFOLDER_A}" && test -n "${SUBFOLDER_B}" || { echo "usage: make test-conflict MASTER=<MooseFS master> SUBFOLDER_A=<existing subfolder> SUBFOLDER_B=<other existing subfolder>"; exit 1; }
	perl -T tests/nbd-bridge-conflict.pl "${MASTER}" "${SUBFOLDER_A}" "${SUBFOLDER_B}"

# Creates, migrates, clones and destroys test guests, and backs one up to local.
# make test-guests NBD=<NBD storage> FILE=<file storage> PEER=<other node> VMID=<first of 4 unused IDs>
.PHONY: test-guests
test-guests:
	@test -n "${NBD}" && test -n "${FILE}" && test -n "${PEER}" && test -n "${VMID}" || { echo "usage: make test-guests NBD=<NBD storage> FILE=<file storage> PEER=<other node> VMID=<first unused ID>"; exit 1; }
	tests/guest-lifecycle.sh "${NBD}" "${FILE}" "${PEER}" "${VMID}"

# Clones disks, VMs and containers on the test storages; uses 10 IDs from VMID.
# make test-clone NBD=<NBD storage> OTHER=<other MooseFS storage> VMID=<first of 10 unused IDs>
.PHONY: test-clone
test-clone:
	@test -n "${NBD}" && test -n "${OTHER}" && test -n "${VMID}" || { echo "usage: make test-clone NBD=<NBD storage> OTHER=<other MooseFS storage> VMID=<first of 10 unused IDs>"; exit 1; }
	perl -T tests/clone.pl "${NBD}" "${OTHER}" "${VMID}"
	perl -T tests/clone-mmp.pl "${NBD}" "${VMID}"
	tests/guest-clone.sh "${NBD}" "${OTHER}" "${VMID}"

# Creates and deletes a test disk. make test-nbd STORAGE=<NBD storage> VMID=<unused ID>
.PHONY: test-nbd
test-nbd:
	@test -n "${STORAGE}" && test -n "${VMID}" || { echo "usage: make test-nbd STORAGE=<NBD storage> VMID=<unused ID>"; exit 1; }
	perl -T tests/nbd-mapping.pl "${STORAGE}" "${VMID}"
	perl -T tests/nbd-map-failure.pl "${STORAGE}" "${VMID}"
	perl -T tests/nbd-lease.pl "${STORAGE}" "${VMID}"
	perl -T tests/nbd-old-bridge.pl "${STORAGE}" "${VMID}"
	perl -T tests/nbd-free.pl "${STORAGE}" "${VMID}"

# Snapshots, clones and templates of qcow2 disks, also of a running VM; uses 3 IDs from VMID.
# make test-qcow2 FILE=<file storage> VMID=<first of 3 unused IDs>
.PHONY: test-qcow2
test-qcow2:
	@test -n "${FILE}" && test -n "${VMID}" || { echo "usage: make test-qcow2 FILE=<file storage> VMID=<first of 3 unused IDs>"; exit 1; }
	perl -T tests/qcow2-snapshots.pl "${FILE}" "${VMID}"
	tests/guest-qcow2.sh "${FILE}" "${VMID}"

# Run on a node whose export entry lacks 'admin', which templates need.
# make test-template-no-admin STORAGE=<MooseFS storage> VMID=<unused ID>
.PHONY: test-template-no-admin
test-template-no-admin:
	@test -n "${STORAGE}" && test -n "${VMID}" || { echo "usage: make test-template-no-admin STORAGE=<MooseFS storage> VMID=<unused ID>"; exit 1; }
	perl -T tests/template-no-admin.pl "${STORAGE}" "${VMID}"

# Adds and removes test storages on this node, under an empty subfolder that exists.
# make test-remove MASTER=<MooseFS master> SUBFOLDER=<empty subfolder> VMID=<unused ID>
.PHONY: test-remove
test-remove:
	@test -n "${MASTER}" && test -n "${SUBFOLDER}" && test -n "${VMID}" || { echo "usage: make test-remove MASTER=<MooseFS master> SUBFOLDER=<empty subfolder> VMID=<unused ID>"; exit 1; }
	tests/storage-remove.sh "${MASTER}" "${SUBFOLDER}" "${VMID}"
	perl -T tests/removal-marker.pl "${MASTER}" "${SUBFOLDER}"

.PHONY: clean
clean:
	rm -rf debian .mfsbdev-build *.deb ${PACKAGE}-*.tar.gz dist *.1 *.tmp
	find . -name '*~' -exec rm {} ';'

.PHONY: distclean
distclean: clean
