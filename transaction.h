// Shared by the system build and the in-memory fault-injection tests.
static NSDictionary *swapped(NSDictionary *before) {
    NSMutableArray *order = [before[@"order"] mutableCopy];
    NSArray *ids = before[@"ids"];
    [order exchangeObjectAtIndex:[order indexOfObject:ids[0]] withObjectAtIndex:[order indexOfObject:ids[1]]];
    return @{@"order":order, @"ids":ids, @"location":before[@"location"]};
}

static BOOL reconcile(id pending) {
    if (![pending isKindOfClass:NSDictionary.class]) return NO;
    if (![pending count]) return YES;
    NSDictionary *current=readOrder();
    if (!current) return NO;
    if ([current isEqual:pending]) {
        // Apply a committed rollback if the process stopped before applying it.
        if (replaceOrder(current,current)!=Applied) return NO;
    } else if (![swapped(current) isEqual:pending] ||
               replaceOrder(current,pending)!=Applied) return NO;
    return [pending isEqual:readOrder()] && record(@{});
}

static BOOL switchTo(NSDictionary *before, int target, BOOL trial) {
    NSDictionary *after = swapped(before);
    if (target != firstPath(after) || (trial && target!=Ethernet) || !record(before)) return NO;
    Outcome outcome = replaceOrder(before,after);
    if (outcome == Unchanged) { record(@{}); return NO; }
    // Keep the journal pending while giving up a known working Wi-Fi path.
    // An emergency swap has no known working path to restore.
    if (outcome == Applied && [after isEqual:readOrder()] &&
        (!trial || (verifyCable() && [after isEqual:readOrder()])) && record(@{})) return YES;
    BOOL restored = replaceOrder(after,before)==Applied && [before isEqual:readOrder()] && record(@{});
    report(restored ? @"verification failed; original preference restored" :
                      @"ALERT: rollback unconfirmed; inspect Network settings locally");
    return NO;
}
