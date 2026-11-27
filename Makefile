# pve-tools — 开发与发布辅助
SHELL := /bin/bash
VERSION := 1.0.0
ROOT := $(shell pwd)
DIST := dist/pve-tools-$(VERSION)

.PHONY: help test syntax lint dist install clean

help:
	@echo "make test     运行测试套件"
	@echo "make syntax   bash -n 语法检查"
	@echo "make lint     ShellCheck 静态检查"
	@echo "make dist     打包 dist/pve-tools-$(VERSION).tar.gz"
	@echo "make install  安装到系统（需要 root）"
	@echo "make clean    清理 dist 与日志"

test:
	bash tests/run.sh

syntax:
	@set -e; for f in pve-tools install.sh lib/*.sh modules/*.sh tests/*.sh; do \
		bash -n "$$f" && echo "ok   $$f"; \
	done

lint:
	shellcheck -x pve-tools install.sh lib/*.sh modules/*.sh tests/*.sh

dist: clean
	@mkdir -p $(DIST)/lib $(DIST)/modules $(DIST)/tests $(DIST)/docs
	@install -m 755 pve-tools $(DIST)/pve-tools
	@install -m 755 install.sh $(DIST)/install.sh
	@install -m 644 lib/*.sh $(DIST)/lib/
	@install -m 644 modules/*.sh $(DIST)/modules/
	@install -m 644 tests/*.sh $(DIST)/tests/
	@install -m 644 docs/*.md $(DIST)/docs/
	@install -m 644 README.md LICENSE config.example.conf $(DIST)/
	@tar -C dist -czf dist/pve-tools-$(VERSION).tar.gz pve-tools-$(VERSION)
	@echo "已生成 dist/pve-tools-$(VERSION).tar.gz"

install:
	sudo ./install.sh

clean:
	rm -rf dist
