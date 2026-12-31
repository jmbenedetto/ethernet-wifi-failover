#pragma once

enum { Ethernet, WiFi, Paths };
enum { Unknown = -1, Down = 0, Up = 1 };
enum { Hold = -1, Interval = 5, Threshold = 2, InitialDelay = 30, MaxDelay = 600, Stable = 60 };

enum { CableWait = 60 * 60 };

typedef struct {
    double nextCable;
    int failures;
    int delay;
    double nextAttempt;
    double last;
    double healthySince;
    int recovering;
} Policy;

// A sample gap or topology change invalidates the evidence, NOT the cooldown.
// In particular, our own change of service order must not restart the backoff.
static inline void breakStreak(Policy *p) {
    p->failures = 0;
    p->recovering = 0;
}

static inline int decide(Policy *p, double now, int first, int internet, int linkReady) {
    if (now <= p->last || now - p->last > 2 * Interval) breakStreak(p);
    p->last = now;
    // Count from first observing Wi-Fi first, not from cable link recovery.
    // Missing samples do not start another hour or allow an earlier trial.
    if (first==Ethernet) p->nextCable=0;
    if (first==WiFi && !p->nextCable) p->nextCable=now+CableWait;
    if (first == Hold || internet == Unknown) {
        breakStreak(p);
        return Hold;
    }
    if (internet == Up) {
        p->failures = 0;
        if (!p->recovering) {
            p->healthySince = now;
            p->recovering = 1;
        }
        if (now - p->healthySince >= Stable) {
            p->delay = 0;
            p->nextAttempt = 0;
        }
        if (first==WiFi && linkReady && now>=p->nextCable && now>=p->nextAttempt)
            return Ethernet;
        return Hold;
    }
    p->recovering = 0;
    if (p->failures < Threshold) p->failures++;
    if (p->failures < Threshold || now < p->nextAttempt) return Hold;
    return first == WiFi ? Ethernet : WiFi;
}

// An unsuccessful trial leaves Wi-Fi first. Wait another full hour unless it fails.
static inline void triedCable(Policy *p, double now) {
    p->nextCable=now+CableWait;
    breakStreak(p);
}

// Also charge a failed preference write or a dry-run attempt. A VPN may
// take time to reconnect after the service order has been committed.
static inline void attempted(Policy *p, double now) {
    p->delay = p->delay ? 2 * p->delay : InitialDelay;
    if (p->delay > MaxDelay) p->delay = MaxDelay;
    p->nextAttempt = now + p->delay;
    breakStreak(p);
}
