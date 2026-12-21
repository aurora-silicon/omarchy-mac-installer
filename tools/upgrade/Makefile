# aurora-upgrade: make install DESTDIR=... PREFIX=/usr
PREFIX ?= /usr
PYTHON ?= /usr/bin/python3
REPO := ../..

install:
	install -Dm0755 aurora-upgrade $(DESTDIR)$(PREFIX)/bin/aurora-upgrade
	install -Dm0644 aurora_owner.py $(DESTDIR)$(PREFIX)/bin/aurora_owner.py
	install -Dm0755 aurora_esp_check.py $(DESTDIR)$(PREFIX)/bin/aurora-esp-check
	install -Dm0755 aurora-stage1-enrol.sh $(DESTDIR)$(PREFIX)/lib/aurora/aurora-stage1-enrol.sh
	install -Dm0755 aurora-auth-pty.sh $(DESTDIR)$(PREFIX)/lib/aurora/aurora-auth-pty.sh

check:
	sh -n aurora-stage1-enrol.sh
	sh -n aurora-auth-pty.sh
	cd $(REPO) && $(PYTHON) -I -m unittest discover -s tests -p 'test_upgrade.py' -v
	cd $(REPO) && $(PYTHON) -I -m unittest discover -s tests -p 'test_stage1_owner_enrol.py' -v
	cd $(REPO) && $(PYTHON) -I -m unittest discover -s tests -p 'test_esp_stage2_check.py' -v

.PHONY: install check

# Optional companion for distributions shipping the ordinary slim Mach-O pair.
install-stage1:
	install -Dm0644 aurora_stage1.py $(DESTDIR)$(PREFIX)/lib/aurora/aurora_stage1/__init__.py
	install -Dm0644 $(REPO)/aura/tools/fill_stage1_config.py $(DESTDIR)$(PREFIX)/lib/aurora/aurora_stage1/fill_stage1_config.py
	install -Dm0644 $(REPO)/aura/tools/macho_boot_object.py $(DESTDIR)$(PREFIX)/lib/aurora/aurora_stage1/macho_boot_object.py

.PHONY: install-stage1

check-stage1:
	@set -eu; root=$$(mktemp -d); trap 'rm -rf -- "$${root:?}"' EXIT; \
	$(MAKE) install-stage1 DESTDIR="$$root" PREFIX=/usr; \
	$(PYTHON) -I -B check_stage1_pair.py "$$root/usr/lib/aurora"

.PHONY: check-stage1
