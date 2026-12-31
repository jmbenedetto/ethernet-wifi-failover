# Pass OUT as an existing directory for out-of-tree builds.
OUT ?= .
CFLAGS = -O2 -Wall -Wextra -Werror
MAC = -mmacosx-version-min=13 -fobjc-arc -framework Foundation -framework SystemConfiguration

.PHONY: all test
all: $(OUT)/monitor

$(OUT)/monitor: failover.m policy.h deploy_client.m deploy_shared.h deploy_state.h
	clang $(CFLAGS) $(MAC) failover.m deploy_client.m -o $@

$(OUT)/deploy: deploy.m deploy_shared.h deploy_state.h
	clang $(CFLAGS) $(MAC) deploy.m -o $@

$(OUT)/switch: failover.m policy.h transaction.h deploy_shared.h deploy_state.h
	clang $(CFLAGS) $(MAC) -DENABLE_SWITCH failover.m -o $@

test: all $(OUT)/switch $(OUT)/deploy
	clang $(CFLAGS) $(MAC) test_deploy.m -o $(OUT)/test_deploy
	$(OUT)/test_deploy $(OUT)
	codesign --verify $(OUT)/deploy
	$(OUT)/deploy; test $$? -eq 77
	$(OUT)/monitor deploy --force; test $$? -eq 64
	$(OUT)/switch deploy; test $$? -eq 64
	test "$$($(OUT)/switch --deployment-protocol)" = ready-v1
	$(OUT)/deploy --force; test $$? -eq 64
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
