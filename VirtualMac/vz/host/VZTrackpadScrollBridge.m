#import "VZTrackpadScrollBridge.h"

#import <QuartzCore/QuartzCore.h>
#import <math.h>

// These values come from the macOS 13.2.1 MultitouchHID and IOHIDFamily
// implementations. The original IOHID acceleration source is available at:
// https://github.com/apple-oss-distributions/IOHIDFamily/blob/IOHIDFamily-2238.100.59/IOHIDEventSystemPlugIns/IOHIDAcceleration.cpp
//
// MultitouchHID is not open source. The constants and state transitions below
// were reconstructed from Ghidra decompilation of build 22D68's
// MTChordIntegrating momentum-history/timer functions,
// MTTrackpadEventDispatcher scroll functions, and MTMouseEventDispatcher
// surface-mouse functions. The reproducible Ghidra exporters live under
// scripts/research/ExportMomentumDecomp.java and ExportScrollingPipeline.java.
// The caller supplies the root IOHID scroll delta and phase, before UIKit's
// gesture-recognizer state machine or iPad-tuned accelerated child is used.

enum {
    VZScrollPhaseBegan = 1,
    VZScrollPhaseChanged = 4,
    VZScrollPhaseEnded = 8,
    VZScrollPhaseCancelled = 16,
    VZScrollPhaseMayBegin = 32,
};

typedef struct {
    double deltaTimeMS;
    double magnitude;
} VZScrollHistoryEntry;

typedef struct {
    VZScrollHistoryEntry entries[9];
    NSUInteger count;
    double lastTimestamp;
    NSInteger direction;
} VZScrollAcceleratorAxis;

typedef struct {
    VZTrackpadScrollEmitter emitter;
    void *emitterContext;
    dispatch_source_t momentumTimer;
    VZScrollAcceleratorAxis acceleratorX;
    VZScrollAcceleratorAxis acceleratorY;
    CGVector filteredVelocity;
    double gestureStartTime;
    double lastInputTime;
    double lastMotionTime;
    double sampleInterval;
    CGVector lastMovingRaw;
    CGVector momentumVelocity;
    CGVector momentumRemainder;
    double momentumStartTime;
    double momentumLastTickTime;
    BOOL momentumDidBegin;
    uint64_t momentumGeneration;
    BOOL activeGesture;
    BOOL activeDidBegin;
    BOOL contactMayBegin;
    double lastSourceTimestamp;
    CGVector lastSourceRaw;
    NSUInteger lastSourcePhase;
    CGVector sourceRemainder;
    // Axis locking (see applyAxisLock): a two-finger gesture is almost always
    // meant to be purely vertical or purely horizontal, but the finger stream
    // always carries a little cross-axis noise. Without this, a vertical
    // scroll leaks a few horizontal mickeys into the guest and AppKit/WebKit
    // interpret them as a sideways pan. The lock is chosen once per gesture
    // (dominant accumulated axis) and applied to that gesture's momentum tail.
    CGVector axisAccumulator;
    int axisLock;               // VZAxisLockNone/Horizontal/Vertical
    int momentumAxisLock;
    // Presentation scale applied only to the injected deltas. The internal
    // velocity estimate, the momentum thresholds, and the momentum integral
    // all keep the device's own mickey scale, so a light flick still starts
    // momentum when the user lowers the scrolling speed.
    double outputScale;
    CGVector outputRemainder;
} VZMacScrollPipeline;

// Axis-lock tuning. The raw values are integral IOHID mickeys per report, so
// a normal vertical swipe accumulates ~50-400 mickeys while the cross-axis
// noise during that swipe is usually <10. A 6-mickey accumulator therefore
// locks within the first few reports of a gesture, which is early enough to
// hide the initial wobble. A 1.5x dominance ratio keeps genuinely diagonal
// input unlocked until one axis clearly wins. The per-event 3x rule suppresses
// the obviously off-axis component before the accumulator crosses the
// threshold, so a clean swipe never emits a single stray cross-axis mickey.
enum {
    VZAxisLockNone = 0,
    VZAxisLockHorizontal = 1,
    VZAxisLockVertical = 2,
};

static const double kAxisLockThreshold = 6.0;
static const double kAxisLockDominanceRatio = 1.5;
static const double kAxisLockImmediateRatio = 3.0;

static VZMacScrollPipeline gTrackpadPipeline;
static VZMacScrollPipeline gSurfaceMousePipeline;
static VZMacScrollPipeline gTouchPipeline;

static void resetAxis(VZScrollAcceleratorAxis *axis)
{
    memset(axis, 0, sizeof(*axis));
}

static double trackpadCurve(double velocity)
{
    // HIDTrackpadScrollAcceleration=0.3125 interpolates equally between the
    // 0.125 and 0.5 curves published by the Ventura trackpad service.
    const double gainLinear = 0.925;
    const double gainParabolic = 0.75;
    const double tangentLinear = 6.3;
    const double tangentRoot = 12.0;
    const double deviceScale = 400.0 / 67.0;
    const double cursorScale = 96.0 / 67.0;
    double x = velocity / deviceScale;
    double y0 = gainLinear * tangentLinear +
        pow(gainParabolic * tangentLinear, 2.0);
    double slope = gainLinear +
        2.0 * tangentLinear * gainParabolic * gainParabolic;
    double intercept = y0 - slope * tangentLinear;
    double y;
    if (x <= tangentLinear) {
        y = gainLinear * x + pow(gainParabolic * x, 2.0);
    } else if (x <= tangentRoot) {
        y = slope * x + intercept;
    } else {
        double rootY = slope * tangentRoot + intercept;
        double rootSlope = 2.0 * rootY * slope;
        double rootIntercept = rootY * rootY - rootSlope * tangentRoot;
        y = sqrt(MAX(0.0, rootSlope * x + rootIntercept));
    }
    return y * cursorScale;
}

static double accelerateAxis(VZScrollAcceleratorAxis *axis,
                             double value,
                             double timestamp,
                             BOOL momentum)
{
    // IOHIDPointerScrollFilter feeds momentum at its 60 Hz dispatch rate but
    // normalizes the result back to the device's default 67 Hz rate.
    const double momentumMultiplier = 60.0 / 67.0;
    double input = value * (momentum ? momentumMultiplier : 1.0);
    double deltaTimeMS = axis->lastTimestamp > 0
        ? (timestamp - axis->lastTimestamp) * 1000.0 : 500.0;
    axis->lastTimestamp = timestamp;
    NSInteger direction = input > 0 ? 1 : (input < 0 ? -1 : axis->direction);
    if (axis->direction != direction || deltaTimeMS > 500.0) {
        axis->count = 0;
        axis->direction = direction;
    }
    if (axis->count == 9) {
        memmove(axis->entries, axis->entries + 1,
                sizeof(axis->entries[0]) * 8);
        axis->count--;
    }
    axis->entries[axis->count++] = (VZScrollHistoryEntry){
        deltaTimeMS, fabs(input)
    };

    double sumTime = 0;
    double sumMagnitude = 0;
    NSUInteger eventCount = 0;
    for (NSInteger i = (NSInteger)axis->count - 1; i >= 0; i--) {
        VZScrollHistoryEntry entry = axis->entries[i];
        sumMagnitude += entry.magnitude;
        eventCount++;
        sumTime += MIN(entry.deltaTimeMS, 150.0);
        if (entry.deltaTimeMS > 150.0 || sumTime >= 500.0)
            break;
    }
    double averageTime = MIN(150.0, MAX(1.0, sumTime / eventCount));
    double averageMagnitude = sumMagnitude / eventCount;
    double velocity = ((2.0 / 65536.0) * averageTime * averageTime -
                       (955.0 / 65536.0) * averageTime +
                       (98369.0 / 65536.0)) * averageMagnitude;
    velocity = MAX(1.0 / 65536.0, velocity);
    double multiplier = trackpadCurve(velocity) / velocity;
    double result = input * multiplier * (6554.0 / 65536.0);
    return result / (momentum ? momentumMultiplier : 1.0);
}

static CGVector acceleratedDelta(VZMacScrollPipeline *pipeline,
                                 CGVector raw, double timestamp, BOOL momentum)
{
    return CGVectorMake(
        accelerateAxis(&pipeline->acceleratorX, raw.dx, timestamp, momentum),
        accelerateAxis(&pipeline->acceleratorY, raw.dy, timestamp, momentum));
}

static double integralMickeys(double value, double *remainder)
{
    // Ventura's VMM input payload contains integral raw trackpad mickeys.
    // UIKit exposes the same physical stream as fractional points, but VMM
    // truncates each raw value independently when serializing it. Preserve
    // the fractions here so slow motion is not lost. Drop an opposite-signed
    // remainder at a real reversal; otherwise the previous direction delays
    // the first reversed mickey and produces a visible pause-then-jump.
    if (value != 0 && *remainder * value < 0)
        *remainder = 0;
    double accumulated = value + *remainder;
    double integral = trunc(accumulated);
    *remainder = accumulated - integral;
    return integral;
}

static CGVector integralRawDelta(VZMacScrollPipeline *pipeline, CGVector raw)
{
    return CGVectorMake(
        integralMickeys(raw.dx, &pipeline->sourceRemainder.dx),
        integralMickeys(raw.dy, &pipeline->sourceRemainder.dy));
}

// Chooses a gesture axis once the accumulated raw movement makes the intent
// unambiguous and then zeroes the perpendicular component. Called for every
// Began/Changed packet; the caller resets the accumulator/lock on Began and
// MayBegin so each physical gesture is decided independently.
static CGVector applyAxisLock(VZMacScrollPipeline *pipeline, CGVector raw)
{
    // Do not let a reversal cancel out accumulated history in the undecided
    // state: a swipe that starts with a tiny tick the other way must still
    // count towards the axis it is actually travelling along.
    if (raw.dx != 0 && pipeline->axisAccumulator.dx * raw.dx < 0)
        pipeline->axisAccumulator.dx = 0;
    if (raw.dy != 0 && pipeline->axisAccumulator.dy * raw.dy < 0)
        pipeline->axisAccumulator.dy = 0;
    pipeline->axisAccumulator.dx += raw.dx;
    pipeline->axisAccumulator.dy += raw.dy;

    if (pipeline->axisLock == VZAxisLockNone) {
        double ax = fabs(pipeline->axisAccumulator.dx);
        double ay = fabs(pipeline->axisAccumulator.dy);
        if (ay >= ax * kAxisLockDominanceRatio &&
            ay >= kAxisLockThreshold) {
            pipeline->axisLock = VZAxisLockVertical;
        } else if (ax >= ay * kAxisLockDominanceRatio &&
                   ax >= kAxisLockThreshold) {
            pipeline->axisLock = VZAxisLockHorizontal;
        }
    }

    if (pipeline->axisLock == VZAxisLockVertical) {
        raw.dx = 0;
    } else if (pipeline->axisLock == VZAxisLockHorizontal) {
        raw.dy = 0;
    } else {
        // Undecided: suppress an obviously off-axis component immediately so
        // the first few reports of a clean swipe are already straight.
        double ax = fabs(raw.dx);
        double ay = fabs(raw.dy);
        if (ay >= ax * kAxisLockImmediateRatio)
            raw.dx = 0;
        else if (ax >= ay * kAxisLockImmediateRatio)
            raw.dy = 0;
    }
    return raw;
}

// ---------------------------------------------------------------------------
// UIKit device-delta scroll stream
// ---------------------------------------------------------------------------
// On iPadOS 14-16 the hardware trackpad is delivered as UIScrollEvent device
// categories 1/2 with iPadOS's own acceleration and momentum already applied.
// VirtualMacApp forwards that stream through its per-frame coalescer rather
// than the reconstructed pipelines above, so it needs its own gesture-axis
// lock: the cross-axis component of a two-finger gesture is finger noise, and
// AppKit/WebKit turn it into stray sideways pans.
//
// The lock is chosen once per gesture from the accumulated raw displacement,
// then reused by the momentum tail of that gesture. Until a lock exists an
// event whose direction sits within the tolerance cone of one axis is
// collapsed onto that axis: an up/down scroll that drifts sideways by up to
// 20 degrees therefore never reaches the guest as a horizontal scroll. A real
// horizontal swipe keeps its own axis, and a genuinely diagonal gesture (no
// axis inside the cone) is passed through untouched.
static const double kUIKitAxisToleranceDegrees = 20.0;
static const double kUIKitAxisLockThreshold = 6.0;
// Different swipes can arrive without a HID phase packet on some iPadOS
// builds; a pause longer than this starts a fresh decision.
static const double kUIKitAxisGestureGap = 0.20;

typedef struct {
    CGVector accumulator;
    CGVector momentumAccumulator;
    int lock;                   // VZAxisLockNone/Horizontal/Vertical
    int momentumLock;
    double lastEventTime;
    double gestureEndTime;
} VZUIKitScrollAxisState;

static VZUIKitScrollAxisState gUIKitAxis;

static void resetUIKitScrollAxis(void)
{
    memset(&gUIKitAxis, 0, sizeof(gUIKitAxis));
}

static int dominantAxis(CGVector vector)
{
    double ax = fabs(vector.dx);
    double ay = fabs(vector.dy);
    if (ax == 0 && ay == 0)
        return VZAxisLockNone;
    return ax >= ay ? VZAxisLockHorizontal : VZAxisLockVertical;
}

static void collapseToAxis(CGVector *raw, CGVector *accelerated, int axis)
{
    if (axis == VZAxisLockVertical) {
        raw->dx = 0;
        accelerated->dx = 0;
    } else if (axis == VZAxisLockHorizontal) {
        raw->dy = 0;
        accelerated->dy = 0;
    }
}

static void accumulateAxis(CGVector *accumulator, CGVector delta)
{
    // A reversal must not cancel the history of the direction it left: a
    // swipe that starts with one tiny tick the other way still belongs to the
    // axis it is actually travelling along.
    if (delta.dx != 0 && accumulator->dx * delta.dx < 0)
        accumulator->dx = 0;
    if (delta.dy != 0 && accumulator->dy * delta.dy < 0)
        accumulator->dy = 0;
    accumulator->dx += delta.dx;
    accumulator->dy += delta.dy;
}

void VZUIKitScrollAxisFilter(CGVector *rawDelta,
                             CGVector *acceleratedDelta,
                             NSUInteger phase,
                             NSUInteger momentumPhase)
{
    if (!rawDelta || !acceleratedDelta)
        return;
    double now = CACurrentMediaTime();
    if (momentumPhase != 0) {
        if (momentumPhase == 1) {
            gUIKitAxis.momentumAccumulator = CGVectorMake(0, 0);
            // The momentum tail belongs to the gesture that just ended, which
            // stored its axis in momentumLock. Other devices share this filter
            // with UIKit momentum of their own, so only inherit a lock from a
            // gesture that ended moments ago; otherwise the tail decides its
            // own axis below.
            if (now - gUIKitAxis.gestureEndTime > kUIKitAxisGestureGap)
                gUIKitAxis.momentumLock = VZAxisLockNone;
        } else if (momentumPhase == 8 || momentumPhase == 16) {
            // Momentum ended; the next gesture must be decided from scratch.
            resetUIKitScrollAxis();
            return;
        }
        if (gUIKitAxis.momentumLock == VZAxisLockNone) {
            accumulateAxis(&gUIKitAxis.momentumAccumulator, *rawDelta);
            double ax = fabs(gUIKitAxis.momentumAccumulator.dx);
            double ay = fabs(gUIKitAxis.momentumAccumulator.dy);
            if (MAX(ax, ay) >= kUIKitAxisLockThreshold)
                gUIKitAxis.momentumLock =
                    dominantAxis(gUIKitAxis.momentumAccumulator);
        }
        collapseToAxis(rawDelta, acceleratedDelta, gUIKitAxis.momentumLock);
        gUIKitAxis.lastEventTime = now;
        return;
    }
    if (phase == VZScrollPhaseMayBegin) {
        resetUIKitScrollAxis();
        gUIKitAxis.lastEventTime = now;
        return;
    }
    if (phase == VZScrollPhaseBegan) {
        // A began packet starts a fresh gesture, but carries that gesture's
        // first displacement, so reset and fall through to accumulate it.
        resetUIKitScrollAxis();
    } else if (now - gUIKitAxis.lastEventTime > kUIKitAxisGestureGap) {
        resetUIKitScrollAxis();
    }
    if (phase == VZScrollPhaseEnded || phase == VZScrollPhaseCancelled) {
        if (gUIKitAxis.lock == VZAxisLockNone)
            gUIKitAxis.lock = dominantAxis(gUIKitAxis.accumulator);
        gUIKitAxis.momentumLock = gUIKitAxis.lock;
        gUIKitAxis.lock = VZAxisLockNone;
        gUIKitAxis.accumulator = CGVectorMake(0, 0);
        gUIKitAxis.lastEventTime = now;
        gUIKitAxis.gestureEndTime = now;
        return;
    }
    if (phase != 0 && phase != VZScrollPhaseBegan &&
        phase != VZScrollPhaseChanged)
        return;
    accumulateAxis(&gUIKitAxis.accumulator, *rawDelta);
    if (gUIKitAxis.lock == VZAxisLockNone) {
        double ax = fabs(gUIKitAxis.accumulator.dx);
        double ay = fabs(gUIKitAxis.accumulator.dy);
        if (ay >= kUIKitAxisLockThreshold &&
            ay >= ax * kAxisLockDominanceRatio) {
            gUIKitAxis.lock = VZAxisLockVertical;
        } else if (ax >= kUIKitAxisLockThreshold &&
                   ax >= ay * kAxisLockDominanceRatio) {
            gUIKitAxis.lock = VZAxisLockHorizontal;
        }
    }
    if (gUIKitAxis.lock != VZAxisLockNone) {
        collapseToAxis(rawDelta, acceleratedDelta, gUIKitAxis.lock);
    } else {
        // Undecided: collapse an event that clearly belongs to one axis. The
        // 20-degree cone is the tolerance that keeps a vertical scroll with
        // sideways drift from ever being judged horizontal.
        const double cone =
            tan(kUIKitAxisToleranceDegrees * M_PI / 180.0);
        double ax = fabs(rawDelta->dx);
        double ay = fabs(rawDelta->dy);
        if (ax > 0 && ay <= ax * cone)
            collapseToAxis(rawDelta, acceleratedDelta,
                           VZAxisLockHorizontal);
        else if (ay > 0 && ax <= ay * cone)
            collapseToAxis(rawDelta, acceleratedDelta, VZAxisLockVertical);
    }
    gUIKitAxis.lastEventTime = now;
}

// Scale a displacement into the presentation units the guest scrolls by.
// Multiplying before the integral keeps the fractional part in a remainder, so
// a low speed setting cannot round a slow scroll down to nothing.
static double scaledOutputMickeys(double value, double scale,
                                  double *remainder)
{
    if (value != 0 && *remainder * value < 0)
        *remainder = 0;
    double accumulated = value * scale + *remainder;
    double integral = trunc(accumulated);
    *remainder = accumulated - integral;
    return integral;
}

static CGVector scaledOutputDelta(VZMacScrollPipeline *pipeline, CGVector raw)
{
    return CGVectorMake(
        scaledOutputMickeys(raw.dx, pipeline->outputScale,
                            &pipeline->outputRemainder.dx),
        scaledOutputMickeys(raw.dy, pipeline->outputScale,
                            &pipeline->outputRemainder.dy));
}

// Lifecycle packets carry no displacement and must always reach the guest:
// dropping a began or an ended would leave AppKit and WebKit mid-gesture.
static void emitLifecycle(VZMacScrollPipeline *pipeline, NSUInteger phase,
                          NSUInteger momentumPhase)
{
    if (!pipeline->emitter)
        return;
    pipeline->emitter(CGVectorMake(0, 0), CGVectorMake(0, 0), phase,
                      momentumPhase, pipeline->emitterContext);
}

// Returns NO when the speed scale reduced this packet to zero displacement.
// The remainder is kept, so the movement is delivered by a later packet
// instead of being lost.
static BOOL emitDelta(VZMacScrollPipeline *pipeline, CGVector raw,
                      NSUInteger phase, NSUInteger momentumPhase,
                      double timestamp)
{
    if (!pipeline->emitter)
        return NO;
    CGVector accelerated = acceleratedDelta(pipeline, raw, timestamp,
                                            momentumPhase != 0);
    CGVector outputRaw = scaledOutputDelta(pipeline, raw);
    CGVector outputAccelerated = CGVectorMake(
        accelerated.dx * pipeline->outputScale,
        accelerated.dy * pipeline->outputScale);
    if (outputRaw.dx == 0 && outputRaw.dy == 0 &&
        outputAccelerated.dx == 0 && outputAccelerated.dy == 0)
        return NO;
    pipeline->emitter(outputRaw, outputAccelerated, phase, momentumPhase,
                      pipeline->emitterContext);
    return YES;
}

static void stopMomentum(VZMacScrollPipeline *pipeline, BOOL emitEnd)
{
    // A dispatch-source handler may already be queued when cancellation
    // occurs. Invalidate it before touching shared state so a stale momentum
    // frame cannot leak into the next (possibly reversed) finger gesture.
    pipeline->momentumGeneration++;
    if (pipeline->momentumTimer) {
        dispatch_source_cancel(pipeline->momentumTimer);
        dispatch_release(pipeline->momentumTimer);
        pipeline->momentumTimer = NULL;
    }
    if (emitEnd && pipeline->momentumDidBegin)
        emitLifecycle(pipeline, 0, VZScrollPhaseEnded);
    pipeline->momentumDidBegin = NO;
    pipeline->momentumVelocity = CGVectorMake(0, 0);
    pipeline->momentumRemainder = CGVectorMake(0, 0);
    pipeline->momentumLastTickTime = 0;
}

// MultitouchHID advances its momentum history one 8 ms decay step per timer
// firing. A dispatch source on the main queue coalesces firings whenever the
// queue is busy, so the tick must derive both its decay and its travel from
// the real elapsed time. Advancing a fixed step per firing instead silently
// drops travel exactly when the main thread is busy injecting scroll deltas,
// which the guest shows as a stuttering momentum tail.
static const double kMomentumDecayInterval = 0.008;
static const double kMomentumMaximumStep = 0.25;

static double momentumBase(CGVector velocity)
{
    const double interval = 1.0 / 60.0;
    double speed = hypot(velocity.dx, velocity.dy) / interval;
    double base = 0.975;
    if (speed < 250.0)
        base -= ((250.0 - MAX(0.0, speed)) / 250.0) * 0.065;
    return base;
}

static double momentumAlpha(double base, double elapsed)
{
    return pow(base, elapsed / kMomentumDecayInterval);
}

static double roundedDelta(double value, double *remainder)
{
    double accumulated = value + *remainder;
    double rounded = nearbyint(accumulated);
    *remainder = accumulated - rounded;
    return rounded;
}

static void momentumTick(VZMacScrollPipeline *pipeline)
{
    double now = CACurrentMediaTime();
    double elapsed = pipeline->momentumLastTickTime > 0
        ? now - pipeline->momentumLastTickTime : 1.0 / 60.0;
    if (elapsed <= 0)
        elapsed = 1.0 / 60.0;
    // A stopped or suspended app must not replay an arbitrarily long decay in
    // one packet; the 2.2 s expiry below closes the sequence instead.
    elapsed = MIN(elapsed, kMomentumMaximumStep);
    pipeline->momentumLastTickTime = now;
    double base = momentumBase(pipeline->momentumVelocity);
    double alpha = momentumAlpha(base, elapsed);
    // momentumVelocity is stored per 60 Hz frame. Integrating the exponential
    // decay over the real interval keeps the total travel independent of how
    // many timer firings were coalesced: distance = v * (1 - e^-kt) / k.
    double decayPerSecond = -log(base) / kMomentumDecayInterval;
    double scale = decayPerSecond > 0.0
        ? 60.0 * (1.0 - alpha) / decayPerSecond
        : elapsed * 60.0;
    CGVector step = CGVectorMake(pipeline->momentumVelocity.dx * scale,
                                 pipeline->momentumVelocity.dy * scale);
    pipeline->momentumVelocity.dx *= alpha;
    pipeline->momentumVelocity.dy *= alpha;
    if (pipeline->momentumAxisLock == VZAxisLockVertical)
        step.dx = 0;
    else if (pipeline->momentumAxisLock == VZAxisLockHorizontal)
        step.dy = 0;
    CGVector raw = CGVectorMake(
        roundedDelta(step.dx, &pipeline->momentumRemainder.dx),
        roundedDelta(step.dy, &pipeline->momentumRemainder.dy));
    BOOL expired = now - pipeline->momentumStartTime >= 2.2;
    BOOL stopped = fabs(pipeline->momentumVelocity.dx) < 0.5 &&
        fabs(pipeline->momentumVelocity.dy) < 0.5;
    if ((raw.dx != 0 || raw.dy != 0) && !expired) {
        if (emitDelta(pipeline, raw, 0,
                      pipeline->momentumDidBegin ? VZScrollPhaseChanged
                                                 : VZScrollPhaseBegan, now))
            pipeline->momentumDidBegin = YES;
    }
    if (expired || stopped)
        stopMomentum(pipeline, YES);
}

static void beginMomentum(VZMacScrollPipeline *pipeline, double timestamp)
{
    // MultitouchHID expires its momentum history after 100 ms and only starts
    // momentum when fingers lift while the latest sample is still moving.
    // Checking filtered velocity alone incorrectly launches momentum after a
    // slow scroll has already settled under stationary fingers.
    if (pipeline->lastMotionTime <= 0 ||
        timestamp - pipeline->lastMotionTime > 0.1 ||
        hypot(pipeline->lastMovingRaw.dx, pipeline->lastMovingRaw.dy) < 5.0)
        return;
    double magnitude = hypot(pipeline->filteredVelocity.dx,
                             pipeline->filteredVelocity.dy);
    if (magnitude < 5.0)
        return;
    CGVector velocity = pipeline->filteredVelocity;
    pipeline->momentumAxisLock = pipeline->axisLock;
    if (fabs(velocity.dx) > 3.0 * fabs(velocity.dy)) {
        if (pipeline->momentumAxisLock == VZAxisLockNone)
            pipeline->momentumAxisLock = VZAxisLockHorizontal;
        velocity.dy = 0;
    } else if (fabs(velocity.dy) > 3.0 * fabs(velocity.dx)) {
        if (pipeline->momentumAxisLock == VZAxisLockNone)
            pipeline->momentumAxisLock = VZAxisLockVertical;
        velocity.dx = 0;
    }

    // Convert the filtered per-report delta into the 60 Hz frame interval
    // used by MultitouchHID's momentum timer.
    double sourceInterval = MIN(0.025, MAX(0.004,
                                          pipeline->sampleInterval));
    // Ventura applies the standard-scroll 0.5 momentum scale before its
    // 60 Hz timer. Without it, a modest release is amplified into a flick.
    double scale = 0.5 * (1.0 / 60.0) / sourceInterval;
    pipeline->momentumVelocity = CGVectorMake(velocity.dx * scale,
                                             velocity.dy * scale);
    pipeline->momentumRemainder = CGVectorMake(0, 0);
    pipeline->momentumStartTime = timestamp;
    pipeline->momentumLastTickTime = timestamp;
    pipeline->momentumDidBegin = NO;
    uint64_t generation = ++pipeline->momentumGeneration;

    pipeline->momentumTimer = dispatch_source_create(
        DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(pipeline->momentumTimer,
                              dispatch_time(DISPATCH_TIME_NOW, 0),
                              NSEC_PER_SEC / 60, NSEC_PER_MSEC);
    dispatch_source_set_event_handler(pipeline->momentumTimer, ^{
        if (generation == pipeline->momentumGeneration)
            momentumTick(pipeline);
    });
    dispatch_resume(pipeline->momentumTimer);
}

static void updateVelocity(VZMacScrollPipeline *pipeline,
                           CGVector raw, double timestamp)
{
    double deltaTime = pipeline->lastInputTime > 0
        ? timestamp - pipeline->lastInputTime : 1.0 / 120.0;
    if (deltaTime > 0.1 || deltaTime <= 0) {
        pipeline->filteredVelocity = CGVectorMake(0, 0);
        pipeline->gestureStartTime = timestamp;
        deltaTime = 1.0 / 120.0;
    }
    pipeline->sampleInterval = pipeline->sampleInterval > 0
        ? pipeline->sampleInterval * 0.75 + deltaTime * 0.25 : deltaTime;
    pipeline->lastInputTime = timestamp;
    double oldMagnitude = hypot(pipeline->filteredVelocity.dx,
                                pipeline->filteredVelocity.dy);
    double newMagnitude = hypot(raw.dx, raw.dy);
    double normalizedTime = deltaTime / 0.008;
    double alpha;
    if (oldMagnitude < newMagnitude) {
        double age = MIN(1.0, MAX(0.0,
            (timestamp - pipeline->gestureStartTime) / 0.4));
        double fast = exp2(-2.0 * normalizedTime);
        double slow = pow(0.8, normalizedTime);
        alpha = fast + age * (slow - fast);
    } else {
        alpha = pow(0.85, normalizedTime);
    }
    CGVector filtered = CGVectorMake(
        (1.0 - alpha) * raw.dx + alpha * pipeline->filteredVelocity.dx,
        (1.0 - alpha) * raw.dy + alpha * pipeline->filteredVelocity.dy);
    if (filtered.dx * raw.dx < 0)
        filtered.dx = 0;
    if (filtered.dy * raw.dy < 0)
        filtered.dy = 0;
    pipeline->filteredVelocity = filtered;
    if (hypot(raw.dx, raw.dy) >= 1.0) {
        pipeline->lastMovingRaw = raw;
        pipeline->lastMotionTime = timestamp;
    }
}

static void resetPipeline(VZMacScrollPipeline *pipeline)
{
    stopMomentum(pipeline, NO);
    // outputScale is a configuration value, not run state: keep whatever the
    // caller selected and only seed the default for a pipeline that never had
    // one. Resetting it here would silently undo the user's speed setting on
    // every pointer-session reset.
    if (!(pipeline->outputScale > 0.0))
        pipeline->outputScale = 1.0;
    resetAxis(&pipeline->acceleratorX);
    resetAxis(&pipeline->acceleratorY);
    pipeline->activeGesture = NO;
    pipeline->activeDidBegin = NO;
    pipeline->contactMayBegin = NO;
    pipeline->lastSourceTimestamp = -1;
    pipeline->lastSourceRaw = CGVectorMake(0, 0);
    pipeline->lastSourcePhase = 0;
    pipeline->sourceRemainder = CGVectorMake(0, 0);
    pipeline->outputRemainder = CGVectorMake(0, 0);
    pipeline->axisAccumulator = CGVectorMake(0, 0);
    pipeline->axisLock = VZAxisLockNone;
    pipeline->momentumAxisLock = VZAxisLockNone;
    pipeline->filteredVelocity = CGVectorMake(0, 0);
    pipeline->gestureStartTime = 0;
    pipeline->lastInputTime = 0;
    pipeline->lastMotionTime = 0;
    pipeline->sampleInterval = 0;
    pipeline->lastMovingRaw = CGVectorMake(0, 0);
}

static void handlePipeline(VZMacScrollPipeline *pipeline, CGVector rawDelta,
                           NSUInteger phase, CFTimeInterval timestamp)
{
    if (timestamp <= 0)
        timestamp = CACurrentMediaTime();
    BOOL duplicate = timestamp == pipeline->lastSourceTimestamp &&
        phase == pipeline->lastSourcePhase &&
        rawDelta.dx == pipeline->lastSourceRaw.dx &&
        rawDelta.dy == pipeline->lastSourceRaw.dy;
    pipeline->lastSourceTimestamp = timestamp;
    pipeline->lastSourcePhase = phase;
    pipeline->lastSourceRaw = rawDelta;
    if (duplicate)
        return;
    if (phase == VZScrollPhaseMayBegin) {
        // This is the physical two-finger contact packet. macOS cancels an
        // in-flight momentum sequence immediately, before the fingers move.
        if (pipeline->contactMayBegin)
            return;
        pipeline->contactMayBegin = YES;
        pipeline->axisLock = VZAxisLockNone;
        pipeline->axisAccumulator = CGVectorMake(0, 0);
        stopMomentum(pipeline, YES);
        emitLifecycle(pipeline, VZScrollPhaseMayBegin, 0);
        return;
    }
    if (phase == VZScrollPhaseBegan) {
        pipeline->contactMayBegin = NO;
        stopMomentum(pipeline, YES);
        pipeline->activeGesture = YES;
        pipeline->activeDidBegin = NO;
        pipeline->filteredVelocity = CGVectorMake(0, 0);
        pipeline->gestureStartTime = timestamp;
        pipeline->lastInputTime = 0;
        pipeline->lastMotionTime = 0;
        pipeline->sampleInterval = 0;
        pipeline->lastMovingRaw = CGVectorMake(0, 0);
        pipeline->sourceRemainder = CGVectorMake(0, 0);
        pipeline->axisAccumulator = CGVectorMake(0, 0);
        pipeline->axisLock = VZAxisLockNone;
    }
    if (phase == VZScrollPhaseBegan || phase == VZScrollPhaseChanged) {
        if (phase == VZScrollPhaseChanged && pipeline->momentumTimer) {
            stopMomentum(pipeline, YES);
            pipeline->activeGesture = YES;
            pipeline->activeDidBegin = NO;
            pipeline->filteredVelocity = CGVectorMake(0, 0);
            pipeline->gestureStartTime = timestamp;
            pipeline->lastInputTime = 0;
            pipeline->lastMotionTime = 0;
            pipeline->sampleInterval = 0;
        }
        if (!pipeline->activeGesture) {
            pipeline->activeGesture = YES;
            pipeline->activeDidBegin = NO;
            pipeline->filteredVelocity = CGVectorMake(0, 0);
            pipeline->gestureStartTime = timestamp;
            pipeline->lastInputTime = 0;
            pipeline->lastMotionTime = 0;
            pipeline->sampleInterval = 0;
        }
        // Keep the contact lifecycle at the HID seam, while converting
        // UIKit's fractional displacement into the integral raw mickeys that
        // the real Mac VMM receives.
        CGVector integralRaw = integralRawDelta(pipeline, rawDelta);
        integralRaw = applyAxisLock(pipeline, integralRaw);
        updateVelocity(pipeline, integralRaw, timestamp);
        NSUInteger emittedPhase = pipeline->activeDidBegin
            ? VZScrollPhaseChanged : VZScrollPhaseBegan;
        if (emitDelta(pipeline, integralRaw, emittedPhase, 0, timestamp))
            pipeline->activeDidBegin = YES;
    } else if (phase == VZScrollPhaseEnded ||
               phase == VZScrollPhaseCancelled) {
        if (pipeline->activeDidBegin)
            emitLifecycle(pipeline, phase, 0);
        pipeline->activeGesture = NO;
        pipeline->activeDidBegin = NO;
        pipeline->contactMayBegin = NO;
        if (phase == VZScrollPhaseEnded)
            beginMomentum(pipeline, timestamp);
        else
            stopMomentum(pipeline, NO);
    }
}

void VZTrackpadScrollBridgeConfigure(VZTrackpadScrollEmitter emitter,
                                     void * _Nullable context)
{
    NSCAssert(NSThread.isMainThread, @"trackpad bridge must use main thread");
    stopMomentum(&gTrackpadPipeline, NO);
    gTrackpadPipeline.emitter = emitter;
    gTrackpadPipeline.emitterContext = context;
    resetPipeline(&gTrackpadPipeline);
}

// Presentation speed multiplier for the trackpad pipeline. 1.0 keeps the
// Ventura curve untouched; lower values move the guest content less for the
// same finger travel, which is what a small Magic Keyboard trackpad needs.
void VZTrackpadScrollBridgeSetOutputScale(double scale)
{
    NSCAssert(NSThread.isMainThread, @"trackpad bridge must use main thread");
    if (!(scale > 0.0))
        scale = 1.0;
    gTrackpadPipeline.outputScale = MIN(4.0, scale);
    gTrackpadPipeline.outputRemainder = CGVectorMake(0, 0);
}

void VZTrackpadScrollBridgeHandle(CGVector rawDelta,
                                  NSUInteger phase,
                                  CFTimeInterval timestamp)
{
    // Called only by a main-thread gesture recognizer. Avoid an Objective-C
    // thread query in this 120 Hz path.
    handlePipeline(&gTrackpadPipeline, rawDelta, phase, timestamp);
}

void VZTrackpadScrollBridgeInterruptMomentum(void)
{
    // -[_UIInterruptScrollDecelerationGestureRecognizer
    // _scrollingChangedWithEvent:] recognizes a MayBegin scroll, while its
    // hover path recognizes the trackpad finger count changing from zero to
    // one. UIScrollView responds by stopping deceleration immediately. Mirror
    // that exact seam for momentum generated by this bridge.
    stopMomentum(&gTrackpadPipeline, YES);
}

BOOL VZTrackpadScrollBridgeHasMomentum(void)
{
    return gTrackpadPipeline.momentumTimer != NULL;
}

void VZSurfaceMouseScrollBridgeConfigure(VZTrackpadScrollEmitter emitter,
                                         void * _Nullable context)
{
    stopMomentum(&gSurfaceMousePipeline, NO);
    gSurfaceMousePipeline.emitter = emitter;
    gSurfaceMousePipeline.emitterContext = context;
    resetPipeline(&gSurfaceMousePipeline);
}

void VZSurfaceMouseScrollBridgeHandle(CGVector rawDelta,
                                      NSUInteger phase,
                                      CFTimeInterval timestamp)
{
    handlePipeline(&gSurfaceMousePipeline, rawDelta, phase, timestamp);
}

void VZSurfaceMouseScrollBridgeInterruptMomentum(void)
{
    stopMomentum(&gSurfaceMousePipeline, YES);
}

BOOL VZSurfaceMouseScrollBridgeHasMomentum(void)
{
    return gSurfaceMousePipeline.momentumTimer != NULL;
}

// Presentation speed multiplier for Magic Mouse surface scrolling. The
// pipeline reconstructs the macOS curve, so the caller can slow the injected
// content travel without changing the reconstructed momentum estimate.
void VZSurfaceMouseScrollBridgeSetOutputScale(double scale)
{
    NSCAssert(NSThread.isMainThread, @"surface mouse bridge must use main thread");
    if (!(scale > 0.0))
        scale = 1.0;
    gSurfaceMousePipeline.outputScale = MIN(4.0, scale);
    gSurfaceMousePipeline.outputRemainder = CGVectorMake(0, 0);
}

void VZTouchScrollBridgeConfigure(VZTrackpadScrollEmitter emitter,
                                  void * _Nullable context)
{
    // Called only by a main-thread gesture recognizer.
    stopMomentum(&gTouchPipeline, NO);
    gTouchPipeline.emitter = emitter;
    gTouchPipeline.emitterContext = context;
    resetPipeline(&gTouchPipeline);
}

void VZTouchScrollBridgeHandle(CGVector translationDelta,
                               NSUInteger phase,
                               CFTimeInterval timestamp,
                               CGFloat speed)
{
    NSCAssert(NSThread.isMainThread, @"touch bridge must use main thread");
    // UIKit translations are display points, while MultitouchHID supplies
    // trackpad mickeys. This calibrated conversion places one point near the
    // middle of Ventura's native trackpad curve. The existing speed control
    // remains a touch-only multiplier; 0.25 is the established default.
    // A touchscreen point spans much more physical travel than one trackpad
    // mickey. Keep touch on its independent control, but enter the native
    // acceleration curve at one quarter of the previous scale. At the 0.25
    // default this is 1.25 mickeys per point instead of 5.
    CGFloat scale = 5.0 * MAX(0.1, MIN(1.0, speed));
    CGVector raw = CGVectorMake(translationDelta.dx * scale,
                               translationDelta.dy * scale);
    handlePipeline(&gTouchPipeline, raw, phase, timestamp);
}

void VZTouchScrollBridgeInterruptMomentum(void)
{
    BOOL hadMomentum = gTouchPipeline.momentumTimer != NULL;
    stopMomentum(&gTouchPipeline, YES);
    if (hadMomentum && gTouchPipeline.emitter) {
        // Ending our timer stops the packets generated by this bridge, but it
        // does not necessarily cancel deceleration already owned by AppKit or
        // an asynchronous WebKit scroller in the guest. A real trackpad sends
        // a zero-delta MayBegin packet as soon as fingers touch its surface;
        // that packet is the guest-visible interruption signal. Direct touch
        // has no native HID contact packet, so synthesize only this lifecycle
        // edge. A following two-finger pan begins a normal new sequence and
        // clears contactMayBegin in handlePipeline().
        gTouchPipeline.contactMayBegin = YES;
        gTouchPipeline.emitter(CGVectorMake(0, 0), CGVectorMake(0, 0),
                               VZScrollPhaseMayBegin, 0,
                               gTouchPipeline.emitterContext);
    }
}

BOOL VZTouchScrollBridgeHasMomentum(void)
{
    return gTouchPipeline.momentumTimer != NULL;
}

void VZTrackpadScrollBridgeReset(void)
{
    NSCAssert(NSThread.isMainThread, @"trackpad bridge must use main thread");
    resetPipeline(&gTrackpadPipeline);
    resetPipeline(&gSurfaceMousePipeline);
    resetPipeline(&gTouchPipeline);
    resetUIKitScrollAxis();
}
