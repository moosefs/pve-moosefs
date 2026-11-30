VERSION=0.1.11
PACKAGE=libpve-storage-custom-moosefs-perl
PKGREL=1

DESTDIR=
PREFIX=/usr
SBINDIR=${PREFIX}/sbin
DOCDIR=${PREFIX}/share/doc/${PACKAGE}
DATADIR=${PREFIX}/share/${PACKAGE}

export PERLDIR=${PREFIX}/share/perl5

SOURCES=MooseFSPlugin.pm

ARCH=all
MFSBDEV_COMMIT=0d5de3694ef0015d5c2dc0d0f9eebe3847a0cb9e
MFSBDEV_REPO?=https://github.com/Zorlin/moosefs-mfsbdev-patches.git
MFSBDEV_SOURCE?=
MFSBDEV_ARCH:=$(shell dpkg --print-architecture)
MFSBDEV_PACKAGE=pve-moosefs-mfsbdev
MFSBDEV_DEB=${MFSBDEV_PACKAGE}_${VERSION}-${PKGREL}_${MFSBDEV_ARCH}.deb
MFSBDEV_BUILD=${CURDIR}/.mfsbdev-build
MFSBDEV_BINARY=${MFSBDEV_BUILD}/build/mfsclient/mfsbdev

DEB=${PACKAGE}_${VERSION}-${PKGREL}_${ARCH}.deb

all: deb

.PHONY: dinstall
dinstall: deb
	dpkg -i ${MFSBDEV_DEB} ${DEB}

.PHONY: install
install:
	install -d ${DESTDIR}${PERLDIR}/PVE/Storage/Custom
	for i in ${SOURCES}; do install -D -m 0644 $$i ${DESTDIR}${PERLDIR}/PVE/Storage/Custom/$$i; done
	install -D -m 0644 pve-moosefs-nbd.conf ${DESTDIR}${PREFIX}/lib/modprobe.d/pve-moosefs-nbd.conf
	# Install the patch file
	install -d ${DESTDIR}${DATADIR}
	install -m 0644 pve-moosefs.patch pve-moosefs-capacity.patch pve-container-move.patch ${DESTDIR}${DATADIR}/
	install -m 0755 pve-container-patch pve-ui-patch ${DESTDIR}${DATADIR}/

.PHONY: deb ${DEB} ${MFSBDEV_DEB}
deb: ${DEB} ${MFSBDEV_DEB}
${DEB}:
	rm -rf debian
	mkdir debian
	make DESTDIR=${CURDIR}/debian install
	install -d -m 0755 debian/DEBIAN
	sed -e s/@@VERSION@@/${VERSION}/ -e s/@@PKGRELEASE@@/${PKGREL}/ -e s/@@ARCH@@/${ARCH}/ <control.in >debian/DEBIAN/control
	install -D -m 0644 copyright debian/${DOCDIR}/copyright
	install -m 0644 changelog.Debian debian/${DOCDIR}/
	install -m 0644 triggers debian/DEBIAN/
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

${MFSBDEV_DEB}: ${MFSBDEV_BINARY}
	rm -rf "${MFSBDEV_BUILD}/package"
	install -D -s -m 0755 "${MFSBDEV_BINARY}" "${MFSBDEV_BUILD}/package${PREFIX}/libexec/pve-moosefs/mfsbdev"
	install -D -m 0644 copyright.mfsbdev "${MFSBDEV_BUILD}/package${PREFIX}/share/doc/${MFSBDEV_PACKAGE}/copyright"
	sed -e s/@@VERSION@@/${VERSION}/ -e s/@@PKGRELEASE@@/${PKGREL}/ < changelog.mfsbdev.in | gzip -9n > "${MFSBDEV_BUILD}/package${PREFIX}/share/doc/${MFSBDEV_PACKAGE}/changelog.Debian.gz"
	chmod 0644 "${MFSBDEV_BUILD}/package${PREFIX}/share/doc/${MFSBDEV_PACKAGE}/changelog.Debian.gz"
	install -d "${MFSBDEV_BUILD}/package/DEBIAN"
	sed -e s/@@VERSION@@/${VERSION}/ -e s/@@PKGRELEASE@@/${PKGREL}/ -e s/@@ARCH@@/${MFSBDEV_ARCH}/ < control.mfsbdev.in > "${MFSBDEV_BUILD}/package/DEBIAN/control"
	dpkg-deb --root-owner-group --build "${MFSBDEV_BUILD}/package" "$@"
	lintian "$@"

.PHONY: clean
clean:
	rm -rf debian .mfsbdev-build *.deb ${PACKAGE}-*.tar.gz dist *.1 *.tmp
	find . -name '*~' -exec rm {} ';'

.PHONY: distclean
distclean: clean
