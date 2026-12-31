# Pass OUT as an existing directory for out-of-tree builds.
OUT ?= .
CFLAGS = -O2 -Wall -Wextra -Werror
MAC = -mmacosx-version-min=13 -fobjc-arc -framework Foundation -framework SystemConfiguration

.PHONY: all test
all: $(OUT)/monitor

$(OUT)/monitor: failover.m policy.h
	clang $(CFLAGS) $(MAC) failover.m -o $@

$(OUT)/switch: failover.m policy.h transaction.h
	clang $(CFLAGS) $(MAC) -DENABLE_SWITCH failover.m -o $@

test: all $(OUT)/switch
	clang $(CFLAGS) -std=c17 test.c -o $(OUT)/test
	$(OUT)/test
	clang $(CFLAGS) -fobjc-arc -framework Foundation test_transaction.m -o $(OUT)/test_transaction
	$(OUT)/test_transaction
	plutil -lint local.ethernet-wifi-failover.monitor.plist local.ethernet-wifi-failover.plist
	codesign --verify $(OUT)/monitor
	codesign --verify $(OUT)/switch
	! nm -u $(OUT)/monitor | grep -E 'SCNetworkSetSetServiceOrder|SCPreferences(Commit|Apply)'
	$(OUT)/monitor --active en1 en2 example.invalid; test $$? -eq 64
	$(OUT)/monitor --once en1 en1; test $$? -eq 64
	$(OUT)/monitor --monitor utun1 en2; test $$? -eq 64
	$(OUT)/switch --active en1 en2 ''; test $$? -eq 77
