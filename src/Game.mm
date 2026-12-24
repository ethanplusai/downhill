// DOWNHILL - a downhill score attack. Objective-C++17, AppKit, Metal. Local records, preferences and optional replay exports.
// clang++ -std=c++17 -O3 -fobjc-arc -framework Cocoa -framework GameController -framework CoreHaptics -framework CoreMedia -framework Metal -framework MetalKit -framework QuartzCore -framework AVFoundation
//   -framework IOKit -framework AudioToolbox -framework CoreVideo -framework CoreGraphics -framework CoreText Game.mm -o Downhill
// Shared.metal and Shaders.metal belong in Contents/Resources (or beside the binary, or the working directory).
//   Downhill                 play
//   Downhill --test          deterministic physics self-test, no GPU, no audio; non-zero exit on failure
//   Downhill --highlight FILE.mp4 [--vertical]   render the winning trick from a deterministic descent
//   Downhill --proof DIR     offscreen frames of the real game as PNGs, then GPU timings for the whole run on stderr
//   Downhill --bench         360 live-paced ticks down the course, no window. Use --bench-hd for 1920x1080.
//   Downhill --ride-bench N  ride for N seconds in a window and report actual presentation times. Add --fullscreen for full screen.
//   Downhill --stats         play, with frame rate, GPU time and internal resolution on stderr every two seconds
//   ... --tier N              hold one quality tier, 0 (finest) to 8 (lightest), in play, --proof or --bench
#import <Cocoa/Cocoa.h>
#import <MetalKit/MetalKit.h>
#import <QuartzCore/QuartzCore.h>
#import <IOKit/ps/IOPowerSources.h>
#include <cstdarg>
#include <functional>
#include "ControllerHaptics.h"
#include "Movie.h"
#include "SnowAudio.h" // Include before the abbreviated macros in Shared.metal.
#include "UI.h"
#include "FilmExport.h"

// ================================================================ the game, independent of window and GPU
struct Game {
    World* W;
    Sim sim;
    replay::Recorder reel;
    replay::Player playback;
    Mode returnMode = M_RESULTS;
    bool autoReplay = true;
    void restore() {
        reel.restoreTracks(sim);
        mode = returnMode;
        modeT = 0;
        open = 0;
        spaceBlock = true;
        playback = replay::Player{};
    }
    void watch() {
        if (!reel.best || mode == M_TITLE || mode == M_REPLAY)
            return;
        if (mode == M_RIDE) {
            if (sim.phase != RIDE)
                return;
            pause();
        }
        returnMode = mode == M_PAUSE ? M_PAUSE : M_RESULTS;
        playback.begin(W, reel.best);
        mode = M_REPLAY;
        modeT = 0;
        hudA = pauseA = resA = titleA = 0;
    }
    CamRig cam;
    Mode mode = M_TITLE;
    Best best;
    bool showHUD = true, muted = false, firstRun = true, spaceBlock = true, scored = false;
    Input in;
    double acc = 0, wall = 0;
    float alpha = 1, modeT = 0, hudA = 0, pauseA = 0, titleA = 1, resA = 0, open = 0;
    Body body{};
    Pulse heard; // what the last tick did, for the sound
    void boot(World* w) {
        W = w;
        sim.reset(w);
        body = sim.cur;
        cam.update(*W, sim, body, .016f, 0, true);
    }
    void go(bool snap) {
        reel.reset();
        playback = replay::Player{};
        if (sim.phase != READY) {
            sim.reset(W);
            open = 0;
        }
        sim.start();
        mode = M_RIDE;
        modeT = 0;
        spaceBlock = true;
        scored = false;
        acc = 0;
        if (snap) {
            body = sim.cur;
            cam.update(*W, sim, body, .016f, (float)wall, true);
        }
    }
    void restart() {
        sim.reset(W);
        go(true);
        open = 0;
        pauseA = resA = 0;
        firstRun = false;
    }
    void act(Act a) {
        if (a == A_WATCH)
            watch();
        else if (a == A_SKIP && mode == M_REPLAY)
            restore();
        else if (a == A_START) {
            if (mode == M_TITLE)
                go(false);
            else if (mode == M_RESULTS)
                restart();
        } else if (a == A_RESUME) {
            if (mode == M_PAUSE) {
                mode = M_RIDE;
                spaceBlock = true;
            }
        } else if (a == A_RESTART) {
            if (mode != M_TITLE)
                restart();
        } else if (a == A_MUTE)
            muted = !muted;
    }
    void pause() {
        if (mode == M_REPLAY) {
            restore();
            return;
        }
        if (mode == M_RIDE && sim.phase == RIDE) {
            mode = M_PAUSE;
            // Losing the device or focus while crouched must not launch a jump on resume.
            sim.prevJump = false;
            sim.load = 0;
            sim.flipAsk = 0;
        }
    }
    // returns true once per run, on the tick the score becomes final: a quick restart after the line still keeps a best
    bool tick(float dt, const Input& raw) {
        dt = mn(dt, .1f);
        if (mode == M_REPLAY) {
            heard = Pulse();
            modeT += dt;
            if (modeT >= playback.clip->duration())
                restore();
            else
                playback.seek(modeT);
            return false;
        }
        in = raw;
        if (spaceBlock) {
            if (!raw.jump)
                spaceBlock = false;
            in.jump = false;
        }
        bool done = false;
        heard = Pulse();
        modeT += dt;
        open = mn(1, open + dt * 2.4f);
        if (mode != M_PAUSE) {
            wall += dt;
            acc += dt;
            while (acc >= Sim::DT) {
                const size_t stamps = sim.stamps.size();
                const int respawns = sim.respawns;
                sim.step(in);
                if (sim.respawns != respawns)
                    sim.stamps.clear();
                if (mode == M_RIDE)
                    reel.record(sim, stamps);
                acc -= Sim::DT;
            }
            alpha = (float)(acc / Sim::DT);
            body = blend(sim.prev, sim.cur, alpha);
            cam.update(*W, sim, body, dt, (float)std::fmod(wall, 4096),
                       sim.trailReset && sim.phase == RIDE && sim.respawns > 0 && sim.fade > .8f);
            heard = sim.pulse;
            sim.pulse = Pulse();
            if (sim.phase == DONE && !scored)
                scored = done = true;
            if (mode == M_RIDE && sim.phase == DONE && sim.doneT > 2.1f) {
                mode = M_RESULTS;
                modeT = 0;
                if (autoReplay && reel.best)
                    watch();
            }
        }
        auto to = [&](float& a, bool on, float k) { a += ((on ? 1.f : 0.f) - a) * (1 - std::exp(-k * dt)); };
        to(titleA, mode == M_TITLE, 5);
        to(hudA, mode == M_RIDE, 5);
        to(pauseA, mode == M_PAUSE, 14);
        to(resA, mode == M_RESULTS, 5);
        return done;
    }
    double simT() const { return sim.time - (1 - alpha) * Sim::DT; }
    float fade() const { return ss(0, 1, open) * (1 - .92f * ss(0, 1, sim.fade)); }
    void draw(UI& ui, int w, int h, float mx_, float my_) {
        ui.begin(w, h, mx_, my_);
        if (mode == M_REPLAY) {
            ui.playing(playback.clip->title, modeT, playback.clip->duration());
            return;
        }
        if (titleA > .01f)
            ui.title(titleA, best, mode == M_TITLE ? modeT : 9);
        if (showHUD && hudA > .01f)
            ui.hud(sim, hudA, firstRun, cam.out);
        if (resA > .01f)
            ui.results(sim, resA, mode == M_RESULTS ? modeT : 9, best);
        if (pauseA > .01f)
            ui.pause(pauseA, muted);
        if (reel.best && (mode == M_PAUSE || mode == M_RESULTS))
            ui.clipActions(mode == M_PAUSE ? pauseA : resA * ss(.8f, 1.2f, modeT));
    }
    void render(Renderer& r, id<MTLCommandBuffer> cb, id<MTLTexture> target, const UIBatch& ui) {
        if (mode == M_REPLAY)
            playback.draw(r, cb, target, ui);
        else
            r.frame(cb, target, sim, body, cam.out, simT(), wall, fade(), ui);
    }
};

// ================================================================ handing frames to the GPU
static int gTier = 0, gRideSeconds = 0;
static bool gStats = false, gFullScreen = false, gTierSet = false; // gTierSet: quality chosen on the command line

// The window benchmark measures display callbacks independently of simulation ticks and submissions.
// Only enabled by --ride-bench. The drawable owns its callback until presentation, including at shutdown.
struct Presentations {
    std::mutex guard;
    std::vector<double> times;
    double start = 0;
    bool interrupted = false; // main thread only
    void record(double t) {
        if (t <= 0)
            return;
        std::lock_guard<std::mutex> lock(guard);
        times.push_back(t);
    }
    void report() {
        std::lock_guard<std::mutex> lock(guard);
        if (interrupted) {
            fprintf(stderr, "Ride interrupted. Keep the game window in front for a display measurement.\n");
            return;
        }
        std::sort(times.begin(), times.end());
        if (times.size() < 2 || times.back() <= times.front()) {
            fprintf(stderr, "No usable Metal presentation timestamps.\n");
            return;
        }
        std::vector<double> gaps;
        int late = 0;
        for (size_t i = 1; i < times.size(); ++i) {
            double ms = (times[i] - times[i - 1]) * 1000;
            gaps.push_back(ms);
            late += ms > 25;
        }
        std::sort(gaps.begin(), gaps.end());
        double span = times.back() - times.front();
        fprintf(stderr,
                "display: %zu frames over %.3f s, %.2f fps, median %.2f ms, p95 %.2f ms, max %.2f ms, %d intervals "
                "over 25 ms\n",
                times.size(), span, gaps.size() / span, gaps[gaps.size() / 2], gaps[gaps.size() * 95 / 100],
                gaps.back(), late);
    }
};
static Presentations displayTimes;

// Optional in-game meter. A completed command buffer may still miss a display refresh.
struct DisplayMeter {
    std::mutex guard;
    double first = 0, last = 0, fps = 0;
    int intervals = 0;
    void reset() {
        std::lock_guard<std::mutex> lock(guard);
        first = last = fps = 0;
        intervals = 0;
    }
    void record(double t) {
        std::lock_guard<std::mutex> lock(guard);
        if (t <= last)
            return;
        if (!last || t - last > 1) {
            first = t;
            intervals = 0;
            fps = 0;
        } else {
            ++intervals;
            if (t - first >= .99) {
                fps = intervals / (t - first);
                intervals = 0;
                first = t;
            }
        }
        last = t;
    }
    double rate() {
        std::lock_guard<std::mutex> lock(guard);
        return fps;
    }
};
static DisplayMeter meter;
struct Took {
    float gpu = -1, turn = -1;
};
// Never waits. Turnaround runs from commit (or the end of our previous frame) to completion, so it counts time lost to other work on the GPU.
static void submit(Renderer& R, id<MTLCommandBuffer> cb, id<CAMetalDrawable> dr, Took* rec) {
    Renderer* r = &R;
    if (dr)
        [cb presentDrawable:dr];
    const double t0 = CACurrentMediaTime();
    r->busy.fetch_add(1);
    [cb addCompletedHandler:^(id<MTLCommandBuffer> c) {
      const double s = c.GPUStartTime, e = c.GPUEndTime;
      if (c.status == MTLCommandBufferStatusError) {
          if (!r->lost.exchange(true))
              fprintf(stderr, "GPU: %s\n", c.error.localizedDescription.UTF8String);
      } else if (e > 0) {
          const double p = r->lastEnd.exchange(e);
          const float g = (float)((e - s) * 1000), t = (float)((e - std::max(t0, p)) * 1000);
          r->gpuMs.store(g);
          r->turnMs.store(t);
          if (rec) {
              rec->gpu = g;
              rec->turn = t;
          }
      }
      r->done.fetch_add(1);
      r->busy.fetch_sub(1);
    }];
    [cb commit];
}
// A slow frame must not force every subsequent frame to wait for the next display tick.
// Keep one frame queued at most. Input and simulation still advance if both slots are busy.
static bool roomFor(const Renderer& R) {
    return R.busy.load() < 2;
}

// ================================================================ --test
static int gFail = 0;
static void check(bool ok, const char* what, const char* fmt, ...) {
    char b[256];
    va_list a;
    va_start(a, fmt);
    vsnprintf(b, sizeof b, fmt, a);
    va_end(a);
    printf("%s  %-34s %s\n", ok ? "pass" : "FAIL", what, b);
    if (!ok)
        gFail++;
}
static void runFor(Sim& s, float sec, const Input& in) {
    for (int i = 0; i < (int)(sec * 120); i++)
        s.step(in);
}
static void place(Sim& s, World& W, float x, float z, float spd, float dir) {
    s.p = v3(x, W.H(x, z), z);
    s.dir = s.yaw = dir;
    s.spd = spd;
    s.air = false;
    s.vy = 0;
    s.steerS = 0;
    s.stampOn = false;
    s.nextGate = 0;
    while (s.nextGate < NGATE && W.gates[s.nextGate].z <= z)
        s.nextGate++;
    float gx, gz;
    W.grad(x, z, .45f, gx, gz);
    s.vy = (gx * std::sin(dir) + gz * std::cos(dir)) * spd;
}
static Input demoInput(const Sim& s);
static int selfTest() {
    static World W;
    double t0 = nowS();
    W.buildCourse();
    W.buildSurface();
    W.plantNear();
    printf("course: drop %.0f m over %.0f m, %d gates, %zu trees, %zu rocks (%.2fs)\n",
           W.H(0, 0) - W.H(W.xc(Z_FINISH), Z_FINISH), Z_FINISH, NGATE, W.nearT.size(), W.rocks.size(), nowS() - t0);
    auto fresh = [&](Sim& s) {
        s.reset(&W);
        s.start();
    };
    {
        // The tile broad phase may admit extra candidates but may never reject a sphere hit.
        Rig rig;
        const V3 eye = v3(1, 2, 1410), right = v3(1, 0, 0), forward = v3(0, 0, 1);
        for (int i = 0; i < 96; ++i) {
            float z = i == 95 ? .02f : (i % 5) * .27f + .6f;
            V3 o = eye + v3((i % 12 - 5.5f) * .14f, (i / 12 - 3.5f) * .16f, z);
            rig.box(o, UP, forward, .04f, .08f, .05f, .01f, 0, .01f, 0, 0);
        }
        for (bool shadow : {false, true}) {
            int w = shadow ? 256 : 322, h = shadow ? 256 : 182, misses = 0, hits = 0;
            std::vector<RiderTile> map(Renderer::riderTiles(w, h));
            Renderer::binRider(map.data(), w, h, rig, 96, eye, right, UP, forward, 1, shadow);
            for (int y = 0; y < h; y += 3)
                for (int x = 0; x < w; x += 3) {
                    V3 offset = v3((2 * x + 1 - w) / float(w), (2 * y + 1 - h) / float(w) * (shadow ? 1 : -1), 0);
                    V3 o = shadow ? eye + offset : eye, d = shadow ? forward : norm(forward + offset);
                    auto& tile = map[(y / RIDER_TILE) * ((w + RIDER_TILE - 1) / RIDER_TILE) + x / RIDER_TILE];
                    for (int i = 0; i < 96; i++) {
                        const auto& b = rig.P[i];
                        V3 v = v3(b.o.x, b.o.y, b.o.z) - o;
                        v = v - d * mx(0, dot(v, d));
                        if (len(v) < b.e.w + b.m.z + (shadow ? .02f : .03f)) {
                            hits++;
                            if (!(tile.bits[i / 32] & (1u << (i % 32))))
                                misses++;
                        }
                    }
                }
            check(hits > 0 && !misses, shadow ? "shadow tile coverage" : "rider tile coverage",
                  "%d sphere hits, %d missing", hits, misses);
        }
    }
    {
        DisplayMeter sample;
        for (int j = 0; j <= 60; j++)
            sample.record(1 + j / 60.);
        bool good = std::fabs(sample.rate() - 60) < .001;
        for (int j = 1; j <= 30; j++)
            sample.record(2 + j / 30.);
        sample.record(0);
        sample.record(3);
        good &= std::fabs(sample.rate() - 30) < .001;
        sample.reset();
        check(good && sample.rate() == 0, "display frame meter", "60 and 30 Hz, duplicate callbacks, reset");
    }
    {
        Governor full, open;
        full.lock = full.lvl = 0;
        full.limit(3);
        full.feed(1, 1, 5);
        bool good = full.lvl == 3;
        full.limit(5);
        good &= full.lvl == 5;
        full.limit(0);
        good &= full.lvl == 0;
        // Paused frames skip feed(), so power changes must take effect in limit() alone.
        open.lvl = 0;
        open.limit(3);
        good &= open.lvl == 3;
        open.limit(5);
        good &= open.lvl == 5;
        open.limit(0);
        good &= open.lvl == 5; // Let frame timings drive recovery.
        open.lvl = 6;
        open.limit(3);
        good &= open.lvl == 6; // Keep a lower detail level chosen under load.
        check(good, "power limits detail", "battery, low power, back to full");
    }
    Input none, l, r, br, tk, jp;
    l.steer = -1;
    r.steer = 1;
    br.brake = true;
    tk.up = true;
    jp.jump = true;
    {
        Sim a, b, c;
        fresh(a);
        fresh(b);
        fresh(c);
        runFor(a, 3, none);
        runFor(b, 3, none);
        runFor(c, 3, none);
        runFor(a, 1.2f, l);
        runFor(b, 1.2f, none);
        runFor(c, 1.2f, r);
        check(a.p.x < b.p.x - 2 && a.cur.lean < -.2f, "steer left", "dx %.1f m, lean %.2f", a.p.x - b.p.x, a.cur.lean);
        check(c.p.x > b.p.x + 2 && c.cur.lean > .2f, "steer right", "dx %+.1f m, lean %.2f", c.p.x - b.p.x, c.cur.lean);
    }
    {
        Sim a, b;
        fresh(a);
        fresh(b);
        runFor(a, 5, none);
        runFor(b, 5, tk);
        check(b.spd > a.spd + .3f, "tuck is faster", "%.1f vs %.1f m/s", b.spd, a.spd);
        float v = a.spd;
        runFor(a, 1.2f, br);
        check(a.spd < v - 3, "brake", "%.1f to %.1f m/s", v, a.spd);
    }
    {
        Sim a, b;
        fresh(a);
        runFor(a, 3.0f, none);
        b = a;
        runFor(a, .04f, jp);
        runFor(b, .4f, jp);
        float ha = 0, hb = 0, imp = 0;
        for (int i = 0; i < 240; i++) {
            a.step(none);
            b.step(none);
            ha = mx(ha, a.height);
            hb = mx(hb, b.height);
            imp = mx(imp, b.pulse.landing);
        }
        check(ha > .15f && hb > ha, "pop, tapped and loaded", "%.2f m, %.2f m", ha, hb);
        check(imp > 0 && !b.air, "landing", "impact %.2f", imp);
    }
    // Use geometry drawn by the renderer. The board has to pass above the
    // helmet in the air, then finish underneath it on contact.
    auto boardHeight = [](const Sim& s) {
        Rig rig;
        buildRider(s.cur, (float)s.time, rig);
        float board = NAN, helmet = NAN;
        for (const auto& part : rig.P) {
            if ((int)part.m.y == M_GOLD && !std::isfinite(board))
                board = part.o.y;
            if ((int)part.m.y == M_HELMET && !std::isfinite(helmet))
                helmet = part.o.y;
        }
        return board - helmet;
    };
    float rotation = 0, aboveHelmet = -100;
    bool rigOK = true;
    auto fly = [&](float hold, float dir, bool grab, Sim& s, float flipDir = 0.f, float start = .08f, float end = .2f) {
        rotation = 0;
        aboveHelmet = -100;
        rigOK = true;
        fresh(s);
        place(s, W, W.xc(300), 300, 20, W.spineYaw(300));
        int n = 0;
        while (!s.air && n++ < 600) {
            Input q;
            q.steer = mx(-1, mn(1, wrapA(W.spineYaw(s.p.z + 10) - s.yaw) * 2));
            q.jump = s.p.z > 318;
            s.step(q);
        }
        float t = 0;
        while (s.air && n++ < 1600) {
            Input q;
            t += Sim::DT;
            q.steer = t < hold ? dir : 0;
            q.jump = grab && t < s.est - .4f;
            q.flip = t > start && t < end ? flipDir : 0.f;
            s.step(q);
            if (flipDir) {
                float d = boardHeight(s);
                rigOK &= std::isfinite(d);
                aboveHelmet = mx(aboveHelmet, d);
            }
            if (std::fabs(s.flip) > std::fabs(rotation))
                rotation = s.flip;
        }
        return t;
    };
    {
        Sim s;
        float t = fly(0, 0, false, s);
        long base = s.trickScore;
        for (float sign : {-1.f, 1.f}) {
            Sim q;
            fly(0, 0, false, q, sign);
            check(rotation * sign > 1.85f * PI && !q.air && !q.crashes && q.trickScore > base,
                  sign < 0 ? "backflip" : "frontflip", "%.0f degrees, %s, %ld", rotation * 180 / PI, q.bestName.c_str(),
                  q.trickScore);
            check(rigOK && aboveHelmet > .2f && boardHeight(q) < -.35f, "inverted, then upright",
                  "board %.2f m above helmet at peak, %.2f m at landing", aboveHelmet, boardHeight(q));
            Sim combo;
            fly(.55f, 1, true, combo, sign);
            check(!combo.air && !combo.crashes && combo.trickScore > q.trickScore, "flip with a grab and spin",
                  "%s, %ld", combo.bestName.c_str(), combo.trickScore);
        }
        Sim twice, late;
        fly(0, 0, false, twice, -1.f, .08f, 4.f);
        check(!twice.crashes && twice.flips >= 2 && twice.trickScore > base, "held flip on big air", "%s, %ld",
              twice.bestName.c_str(), twice.trickScore);
        fly(0, 0, false, late, 1.f, t - .60f, t - .48f);
        check(late.crashes == 1 && late.trickScore == 0 && late.flips == 0, "under-rotated flip wipes out",
              "%.0f degrees, %d falls, %ld points", rotation * 180 / PI, late.crashes, late.trickScore);
        check(t > .9f && s.crashes == 0, "windlip gives real air", "%.2f s, %.1f m/s", t, s.spd);
    }
    {
        Sim s;
        fly(.55f, 1, false, s);
        check(s.trickScore > 0 && s.crashes == 0, "spin lands square", "%s, %d", s.bestName.c_str(), s.bestTrick);
        Sim q;
        fly(.55f, -1, true, q);
        check(q.bestTrick > s.bestTrick && q.crashes == 0, "grab pays more", "%s, %d", q.bestName.c_str(), q.bestTrick);
    }
    {
        Sim s;
        fresh(s);
        place(s, W, W.xc(300), 300, 18, 0);
        s.air = s.big = true;
        s.airT = 1.2f;
        s.v = v3(0, -6, 18);
        s.spin = PI * .5f;
        s.score = 0;
        s.land();
        check(s.crashes == 1 && s.tumbleT > 0 && s.score == 0, "sideways landing falls", "tumble %.2f s", s.tumbleT);
        runFor(s, 3, none);
        check(s.tumbleT <= 0 && s.spd > 4, "gets up again", "%.1f m/s", s.spd);
    }
    {
        int hits = 0, glances = 0, tried = 0, stuck = 0;
        for (size_t i = 0; i < W.obst.size() && tried < 24; i++) {
            const Obst& o = W.obst[i];
            if (o.kind || o.z < 60 || o.z > 1350 || std::fabs(o.x - W.xc(o.z)) > W.hw(o.z) + 7)
                continue;
            for (float off : {0.f, .9f}) {
                Sim s;
                fresh(s);
                s.nextGate = NGATE;
                float R = o.r + .3f;
                place(s, W, o.x + off * R, o.z - 5, 14, 0);
                s.nextGate = NGATE;
                bool hit = false;
                for (int k = 0; k < 70; k++) {
                    s.step(none);
                    hit |= s.pulse.hit;
                }
                if (off == 0) {
                    tried++;
                    hits += hit && s.crashes;
                } else
                    glances += hit && !s.crashes;
                runFor(s, 4, none);
                stuck += s.spd < 2 && s.respawns == 0;
            }
        }
        check(tried > 5 && hits >= tried * 8 / 10, "timber stops you", "%d of %d", hits, tried);
        check(glances > 0, "a glance only slows you", "%d", glances);
        check(stuck == 0, "never stranded", "%d", stuck);
    }
    {
        Sim s;
        fresh(s);
        s.streak = 6;
        float gz = W.gates[3].z;
        place(s, W, W.gates[3].x + 6.5f, gz - 6, 16, 0);
        int h = s.gatesHit;
        runFor(s, .6f, none);
        check(s.gatesHit == h && s.streak == 0 && s.nextGate == 4, "missed gate breaks the streak", "streak %d",
              s.streak);
        Sim q;
        fresh(q);
        q.streak = 6;
        place(q, W, W.gates[3].x, gz - 6, 16, 0);
        runFor(q, .6f, none);
        check(q.gatesHit == 1 && q.streak == 7 && q.score >= 150, "clean gate scores", "+%ld at x%.1f", q.score,
              q.mult());
    }
    {
        Sim s;
        fresh(s);
        place(s, W, W.xc(600) + W.hw(600) + 36, 600, 12, 0);
        runFor(s, .1f, none);
        check(s.respawns == 1 && std::fabs(s.p.x - W.xc(s.p.z)) < W.hw(s.p.z), "off course recovers", "back at z %.0f",
              s.p.z);
    }
    {
        Sim s;
        fresh(s);
        int n = 0;
        while (s.phase == RIDE && n++ < 120 * 260)
            s.step(none);
        check(s.phase == DONE, "hands off still finishes", "%.1f s, %d falls, score %ld", s.clock, s.crashes, s.score);
    }
    auto run = [&](Sim& s, bool tricks, bool log) {
        fresh(s);
        int n = 0;
        bool air = false;
        float top = 0;
        while (s.phase == RIDE && n++ < 120 * 200) {
            int c = s.crashes, g = s.nextGate, k = s.gatesHit;
            s.step(autopilot(s, tricks));
            if (s.air)
                top = mx(top, s.height);
            if (log && air && !s.air && s.airT > .5f)
                printf("      z %4.0f  air %.2f s  height %.1f m  impact %.2f  %.1f m/s  %s\n", s.p.z, s.airT, top,
                       s.landA, s.spd, s.call.t < .05f ? s.call.a.c_str() : "");
            if (!s.air)
                top = 0;
            air = s.air;
            if (log && s.crashes > c)
                printf("      z %4.0f  fall: %s\n", s.p.z, s.call.a.c_str());
            if (log && s.nextGate > g && s.gatesHit == k)
                printf("      z %4.0f  gate missed\n", s.p.z);
        }
        runFor(s, 6, none);
    };
    Sim a, b, c;
    run(a, true, true);
    run(b, true, false);
    run(c, false, false);
    check(a.phase == DONE && a.clock > 48 && a.clock < 95, "full run, tricks", "%.1f s, top %.0f km/h", a.clock,
          a.maxSpeed * 3.6f);
    check(a.crashes + a.respawns <= 1 && a.gatesHit >= NGATE - 5, "line is rideable", "%d falls, %d of %d gates",
          a.crashes, a.gatesHit, NGATE);
    check(a.trickScore > 1500 && a.longestAir > 1.4f, "tricks score", "%ld, best %s %d, air %.2f s", a.trickScore,
          a.bestName.c_str(), a.bestTrick, a.longestAir);
    check(a.score == b.score && a.clock == b.clock && a.p.x == b.p.x, "deterministic", "score %ld both times", a.score);
    check(c.phase == DONE && c.crashes + c.respawns <= 1, "full run, no tricks", "%.1f s, score %ld, %d gates", c.clock,
          c.score, c.gatesHit);
    check(a.spd < 1 && a.p.z < Z_END + 40, "stops after the finish", "%.1f m/s at z %.0f", a.spd, a.p.z);
    // Exercise the actual game transitions too. A key held through the title screen
    // or pause must never trigger an unintended jump when play starts.
    {
        Game g;
        g.boot(&W);
        g.act(A_START);
        for (int i = 0; i < 24; ++i)
            g.tick(1.f / 60, jp);
        g.tick(1.f / 60, none);
        check(g.mode == M_RIDE && !g.sim.air && g.sim.load == 0, "space on start", "starts on the snow");
        for (int i = 0; i < 90; ++i)
            g.tick(1.f / 60, tk);
        g.pause();
        const float z = g.sim.p.z, clock = g.sim.clock;
        for (int i = 0; i < 90; ++i)
            g.tick(1.f / 60, l);
        check(g.mode == M_PAUSE && g.sim.p.z == z && g.sim.clock == clock, "pause freezes run", "at %.2f s", clock);
        g.act(A_RESUME);
        for (int i = 0; i < 90; ++i)
            g.tick(1.f / 60, none);
        g.autoReplay = false;
        check(g.mode == M_RIDE && g.sim.p.z > z && g.sim.clock > clock, "resume restores run", "%.2f s", g.sim.clock);
        g.act(A_MUTE);
        g.best.score = 5150;
        for (int i = 0; i < 60 * 260 && g.mode == M_RIDE; ++i)
            g.tick(1.f / 60, none);
        check(g.mode == M_RESULTS, "run reaches results", "%.2f s", g.sim.clock);
        check(g.reel.best && g.reel.best->duration() > 2, "auto replay disabled",
              "clip remains available on scorecard");
        g.act(A_START);
        check(g.mode == M_RIDE && g.sim.score == 0 && g.sim.clock == 0 && g.sim.gatesHit == 0 && g.sim.crashes == 0 &&
                  g.best.score == 5150 && g.muted,
              "ride again", "reset state, kept record and sound setting");
        g.tick(1.f / 60, none);
        g.pause();
        g.act(A_RESTART);
        check(g.mode == M_RIDE && g.sim.clock == 0 && !g.sim.air, "restart from pause", "at the top");
    }

    {
        // Run synthetic control reports through a whole descent. The steering helper here
        // supplies stick deflection, so the pad deadzone and response curve are exercised.
        Pad pad;
        Game game;
        game.boot(&W);
        Input input;
        pad.sample({0, 0, 0, 0, PadReport::Jump});
        game.act(pad.frame(game.mode, game.modeT, input));
        pad.reset({0, 0, 0, 0, PadReport::Jump});
        for (int tick = 0; tick < 60 * 140 && (game.mode == M_RIDE || game.mode == M_REPLAY); tick++) {
            Input aim = autopilot(game.sim, true);
            float x = std::copysign(.15f + .83f * std::sqrt(std::fabs(aim.steer)), aim.steer);
            pad.sample({x, 0, aim.brake, aim.up, aim.jump ? PadReport::Jump : 0u});
            Input frame;
            game.act(pad.frame(game.mode, game.modeT, frame));
            game.tick(1.f / 60, frame);
        }
        check(game.mode == M_RESULTS && game.sim.gatesHit >= NGATE - 5 && game.sim.crashes <= 1 &&
                  game.sim.trickScore > 0,
              "gamepad descent", "%d gates, %d falls, %ld from tricks", game.sim.gatesHit, game.sim.crashes,
              game.sim.trickScore);
        game.restart();
        game.tick(1.f / 60, none);
        for (int i = 0; i < 30; ++i)
            game.tick(1.f / 60, jp);
        bool charged = game.sim.load > 0;
        game.pause();
        game.act(A_RESUME);
        game.tick(1.f / 60, none);
        check(charged && !game.sim.air && game.sim.load == 0, "pause cancels crouch", "no phantom jump on resume");
    }
    {
        Game g;
        g.boot(&W);
        g.act(A_START);
        auto ride = [&] {
            bool scored = g.tick(1.f / 60, demoInput(g.sim));
            g.sim.stamps.clear();
            g.sim.trailReset = false;
            return scored;
        };
        for (int i = 0; i < 60 * 90 && g.sim.p.z < 645; ++i)
            ride();
        const auto live = g.sim.cur;
        const double time = g.sim.time;
        const long score = g.sim.score;
        g.act(A_WATCH);
        bool playing = g.mode == M_REPLAY;
        for (int i = 0; i < 70; ++i)
            g.tick(1.f / 60, {});
        g.act(A_SKIP);
        check(playing && g.mode == M_PAUSE && g.sim.time == time && g.sim.score == score && g.sim.p.x == live.p.x &&
                  g.sim.p.z == live.p.z && g.sim.trailReset && !g.sim.stamps.empty(),
              "watch during a ride", "back at %.1fm with original clock, score and tracks", g.sim.p.z);
        g.act(A_RESUME);
        int scored = 0;
        for (int i = 0; i < 60 * 100 && g.mode == M_RIDE; ++i)
            scored += ride();
        auto film = g.reel.best;
        check(g.mode == M_REPLAY && scored == 1 && film && film->jump() && film->points == g.sim.bestTrick &&
                  film->points > 0,
              "automatic best landing", "%s, %d points, %.2f seconds", film ? film->title.c_str() : "none",
              film ? film->points : 0, film ? film->duration() : 0);
        if (film && g.mode == M_REPLAY) {
            const long total = g.sim.score;
            bool planted = true, spray = false;
            for (int i = film->land; i < film->land + 18; i++) {
                const auto& f = film->frames[i];
                planted &= !f.air && std::fabs(f.body.p.y - W.H(f.body.p.x, f.body.p.z)) < .001f;
                spray |= f.emitter.v.w > .9f && f.emitter.p.w > .5f && f.count > film->frames[i - 1].count;
            }
            check(planted && spray, "landing absorbs impact", "first 150ms supported, snow displaced");
            bool consistent = true;
            int shots = 0;
            auto& edit = g.playback;
            for (float t = 0; t < film->duration(); t += 1.f / 60) {
                edit.seek(t);
                int j = int(edit.frame);
                consistent &= std::isfinite(edit.body.p.y) && edit.frame >= film->start &&
                              std::fabs(edit.body.p.z - film->at(j).p.z) < .6f;
                shots |= 1 << edit.director.shot(*film, edit.frame);
                edit.scene.stamps.clear();
            }
            edit.seek(film->screenTime[film->land]);
            const Body& actual = film->frames[film->land].body;
            check(consistent && shots == 15 && std::fabs(actual.p.z - edit.body.p.z) < .001f &&
                      std::fabs(actual.p.y - edit.body.p.y) < .001f && edit.scene.trailReset,
                  "slow-motion continuity", "four angles, exact board contact at %.1fm", actual.p.z);
            for (int i = 0; i < 60 * 35 && g.mode == M_REPLAY; ++i)
                scored += g.tick(1.f / 60, {});
            g.act(A_WATCH);
            g.act(A_SKIP);
            check(g.mode == M_RESULTS && scored == 1 && total == g.sim.score, "replay ends and skips",
                  "single score, %ld", total);
        }
        g.act(A_RESTART);
        check(!g.reel.best && !g.playback.clip && g.reel.ring.empty(), "fresh reel", "new run starts empty");
    }
    printf("%s\n", gFail ? "FAILED" : "all passed");
    return gFail ? 1 : 0;
}

// ================================================================ --proof
static bool savePNG(id<MTLTexture> t, NSString* path) {
    int w = (int)t.width, h = (int)t.height;
    std::vector<uint8_t> px((size_t)w * h * 4);
    [t getBytes:px.data()
        bytesPerRow:(NSUInteger)w * 4
         fromRegion:MTLRegionMake2D(0, 0, (NSUInteger)w, (NSUInteger)h)
        mipmapLevel:0];
    NSBitmapImageRep* r = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:nullptr
                                                                  pixelsWide:w
                                                                  pixelsHigh:h
                                                               bitsPerSample:8
                                                             samplesPerPixel:3
                                                                    hasAlpha:NO
                                                                    isPlanar:NO
                                                              colorSpaceName:NSDeviceRGBColorSpace
                                                                 bytesPerRow:w * 3
                                                                bitsPerPixel:24];
    if (!r)
        return false;
    uint8_t* o = r.bitmapData;
    for (size_t i = 0; i < (size_t)w * h; i++) {
        o[i * 3] = px[i * 4 + 2];
        o[i * 3 + 1] = px[i * 4 + 1];
        o[i * 3 + 2] = px[i * 4];
    }
    NSData* d = [r representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
    return d && [d writeToFile:path atomically:NO];
}
// A real ride with the same inputs, recorder, selection and edit as interactive play.
static Input demoInput(const Sim& s) {
    Input in = autopilot(s, true);
    // Carry the line past the blue flags to its lip before turning for gate 9.
    if (!s.air && s.p.z > 447 && s.p.z < 499) {
        const float look = 9 + s.spd * .55f, z = s.p.z + look;
        const auto& lip = KICKS[1];
        float aim = s.W->xc(lip.z) + lip.dx + 1;
        float target = lrp(s.W->lineX(z), aim, ss(466, 501, z));
        in.steer = std::clamp(wrapA(std::atan2(target - s.p.x, look) - s.yaw) * 3.2f, -1.f, 1.f);
        if (s.p.z > 498)
            in.steer *= .4f;
    }
    if (s.air && s.big && s.est > 1.42f && s.airT < .11f)
        in.flip = -1;
    return in;
}
static int highlight(const char* path, bool portrait) {
    static World w;
    static Renderer renderer;
    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
    if (!dev || !renderer.init(&w, dev)) {
        fprintf(stderr, "Metal initialization failed. %s\n", renderer.err.c_str());
        return 1;
    }
    static Game g;
    g.boot(&w);
    g.act(A_START);
    for (int i = 0; i < 60 * 160 && g.mode == M_RIDE; ++i) {
        g.tick(1.f / 60, demoInput(g.sim));
        g.sim.stamps.clear();
        g.sim.trailReset = false;
    }
    if (g.mode != M_REPLAY || !g.reel.best) {
        fprintf(stderr, "Run did not produce a highlight.\n");
        return 1;
    }
    auto clip = g.reel.best;
    fprintf(stderr, "Highlight %s at %.1fm, %.2fs air, %d pts, %d gates, %d falls\n", clip->title.c_str(),
            clip->at(clip->land).p.z, (clip->land - clip->take) / 120.f, clip->points, g.sim.gatesHit, g.sim.crashes);
    replay::Job job;
    if (!job.write(renderer, clip, [NSString stringWithUTF8String:path], portrait)) {
        fprintf(stderr, "Movie export failed. %s\n", job.error.c_str());
        return 1;
    }
    return 0;
}

static int proof(const char* dir) {
    static World W;
    static Renderer R;
    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
    if (!dev) {
        fprintf(stderr, "error: no Metal device\n");
        return 1;
    }
    if (!R.init(&W, dev)) {
        fprintf(stderr, "error: %s\n", R.err.c_str());
        return 1;
    }
    const int w = 1600, h = 900;
    int iw, ih;
    R.setTier(gTier >= 0 ? gTier : TIER_FULL);
    Renderer::budget(w, h, R.ql.scale, iw, ih);
    if (!R.resize(iw, ih)) {
        fprintf(stderr, "error: render targets\n");
        return 1;
    }
    id<MTLTexture> tgt =
        R.tex2(F_OUT, w, h, false, MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead, MTLStorageModeShared);
    static Game g;
    static UI ui;
    ui.dev = dev;
    g.boot(&W);
    bool ok = true;
    // Use the menu's backing-pixel coordinates just as the window's mouse handler does.
    auto checkButtons = [&](std::initializer_list<Act> expected) {
        const auto buttons = ui.hot;
        for (Act a : expected) {
            bool found = false;
            for (const auto& item : buttons) {
                if (item.second != a)
                    continue;
                F4 rect = item.first;
                float px = (rect.x + rect.z / 2) * ui.k;
                float py = (rect.y + rect.w / 2) * ui.k;
                found = ui.hitAt(px, py) == a && px > 0 && px < w && py > 0 && py < h;
                break;
            }
            if (!found) {
                fprintf(stderr, "error: missing or occluded menu action %d\n", (int)a);
                ok = false;
            }
        }
    };

    auto shoot = [&](const char* name) {
        g.draw(ui, w, h, -1, -1);
        id<MTLCommandBuffer> cb = [R.queue commandBuffer];
        g.render(R, cb, tgt, ui.out);
        [cb commit];
        [cb waitUntilCompleted];
        if (cb.status == MTLCommandBufferStatusError) {
            fprintf(stderr, "error: GPU %s\n", cb.error.localizedDescription.UTF8String);
            ok = false;
        }
        float ms = (float)((cb.GPUEndTime - cb.GPUStartTime) * 1000);
        if (name) {
            NSString* p = [[NSString stringWithUTF8String:dir]
                stringByAppendingPathComponent:[NSString stringWithFormat:@"%s.png", name]];
            if (!savePNG(tgt, p)) {
                fprintf(stderr, "error: cannot write %s\n", p.UTF8String);
                ok = false;
            }
            const Sim& s = g.sim;
            fprintf(stderr,
                    "%-16s gpu %5.2f ms  %7d tris  z %6.1f  %4.1f m/s  h %4.1f  lean %+.2f  spin %+.2f  grab %.2f  "
                    "score %ld\n",
                    name, ms, R.lastTris, s.p.z, s.spd, g.body.height, g.body.lean, g.body.spin, g.body.grab, s.score);
        }
        return ms;
    };
    const float dt = 1.f / 60;
    Input none;
    for (int i = 0; i < 200; i++)
        @autoreleasepool {
            g.tick(dt, none);
            if (i % 8 == 0)
                shoot(nullptr);
        }
    shoot("01_title");
    checkButtons({A_START});
    g.act(A_START);
    struct Shot {
        const char* name;
        std::function<bool(const Sim&, const Body&)> on;
    };
    std::vector<Shot> shots = {
        {"02_drop_in", [](const Sim& s, const Body&) { return s.clock > 2.2f; }},
        {"03_carve", [](const Sim& s, const Body& b) { return s.clock > 4.5f && !s.air && std::fabs(b.lean) > .17f; }},
        {"04_first_kicker",
         [](const Sim& s, const Body& b) { return s.p.z > 176 && s.air && b.height > 1.2f && s.airT > .5f; }},
        {"05_gate", [](const Sim& s, const Body&) { return s.p.z > W.gates[3].z - 11; }},
        {"06_windlip", [](const Sim& s, const Body&) { return s.p.z > 334 && s.air && s.airT > .6f; }},
        {"07_landing",
         [](const Sim& s, const Body&) {
             return s.p.z > 340 && !s.air && s.landA > .15f && s.groundT > .13f && s.groundT < .6f;
         }},
        {"08_gully", [](const Sim& s, const Body& b) { return s.p.z > 408 && !s.air && std::fabs(b.lean) > .20f; }},
        {"09_kicker_grab", [](const Sim& s, const Body& b) { return s.p.z > 510 && s.air && b.grab > .9f; }},
        {"10_timber", [](const Sim& s, const Body& b) { return s.p.z > 604 && !s.air && std::fabs(b.lean) > .3f; }},
        {"11_the_step",
         [](const Sim& s, const Body& b) { return s.p.z > 712 && s.air && b.trick > .8f && s.airT > .75f; }},
        {"12_carve_low", [](const Sim& s, const Body& b) { return s.p.z > 806 && !s.air && std::fabs(b.lean) > .17f; }},
        {"13_kicker_three", [](const Sim& s, const Body&) { return s.p.z > 910 && s.air && s.airT > .7f; }},
        {"14_tall_kicker", [](const Sim& s, const Body&) { return s.p.z > 1074 && s.air && s.airT > .8f; }},
        {"15_the_edge",
         [](const Sim& s, const Body& b) { return s.p.z > 1250 && s.air && b.grab > .85f && s.airT > .9f; }},
        {"16_stomp",
         [](const Sim& s, const Body&) { return s.p.z > 1290 && !s.air && s.groundT > .12f && s.groundT < .5f; }},
        {"17_finish", [](const Sim& s, const Body&) { return s.p.z > Z_FINISH - 16; }}};
    std::vector<float> ms;
    std::vector<std::pair<float, float>> byZ;
    size_t next = 0;
    int f = 0;
    double cpu = 0;
    int cn = 0;
    int movieShots = 0;
    while (g.mode != M_RESULTS && f < 60 * 160)
        @autoreleasepool {
            g.tick(dt, demoInput(g.sim));
            f++;
            if (g.mode == M_REPLAY) {
                const auto& p = g.playback;
                const float when[] = {.58f, p.clip->screenTime[p.clip->take] + .14f,
                                      p.clip->screenTime[(p.clip->land + p.clip->take) / 2],
                                      p.clip->screenTime[p.clip->land] + .52f, p.clip->duration() - .65f};
                const char* angles[] = {"30_approach", "31_launch", "32_air", "33_impact", "34_exit"};
                if (movieShots < 5 && g.modeT >= when[movieShots])
                    shoot(angles[movieShots++]);
                else if (f % 5 == 0)
                    shoot(nullptr);
                continue;
            }
            const char* name = nullptr;
            while (next < shots.size()) {
                if (shots[next].on(g.sim, g.body)) {
                    name = shots[next].name;
                    next++;
                    break;
                }
                bool late = false;
                for (size_t k = next + 1; k < shots.size(); k++)
                    if (shots[k].on(g.sim, g.body) && g.sim.p.z > 170) {
                        late = true;
                        break;
                    }
                if (!late)
                    break;
                fprintf(stderr, "%-16s not seen\n", shots[next].name);
                next++;
            }
            if (name || f % 4 == 0) {
                double c0 = nowS();
                float m = shoot(name);
                cpu += (nowS() - c0) * 1000 - m;
                cn++;
                ms.push_back(m);
                byZ.push_back({g.sim.p.z, m});
            }
            if (name && !strcmp(name, "10_timber")) {
                g.pause();
                for (int i = 0; i < 40; i++)
                    g.tick(dt, none);
                shoot("18_pause");
                checkButtons({A_RESUME, A_RESTART, A_MUTE, A_FULL, A_QUIT});
                g.act(A_RESUME);
            }
        }
    if (g.mode != M_RESULTS) {
        fprintf(stderr, "error: no results after 160 seconds\n");
        ok = false;
    }
    for (int i = 0; i < 270; i++)
        @autoreleasepool {
            if (g.mode == M_RESULTS)
                g.best = {g.sim.score, g.sim.clock, true};
            g.tick(dt, none);
            if (i % 6 == 0)
                shoot(nullptr);
        }
    shoot("19_results");
    checkButtons({A_START, A_WATCH, A_SAVE, A_PORTRAIT});
    if (movieShots != 5) {
        fprintf(stderr, "error: missing replay coverage\n");
        ok = false;
    }
    {
        Game keep = g;
        g.restart();
        const float z = 449;
        place(g.sim, W, W.lineX(z), z, 23, W.spineYaw(z));
        g.sim.gatesHit = g.sim.nextGate = FORK_GATE;
        g.sim.clock = 24;
        g.open = g.hudA = 1;
        g.cam.ready = false;
        g.tick(dt, none);
        shoot("35_fork");
        g = keep;
    }
    { // two linked hard turns on open snow, for the edge, the fan and the trench
        Game keep = g;
        g.restart();
        const float z = 548;
        place(g.sim, W, W.xc(z), z, 21, W.spineYaw(z));
        g.sim.em.clear();
        g.sim.cum.clear();
        g.sim.trailReset = true;
        g.cam.ready = false;
        g.open = g.hudA = 1;
        for (int i = 0; i < 74; i++)
            @autoreleasepool {
                Input in;
                in.steer = i < 24 ? -1.f : i < 56 ? 1.f : -1.f;
                g.tick(dt, in);
                if (i == 21)
                    shoot("20_carve_left");
                else if (i == 52)
                    shoot("21_carve_right");
                else if (i & 1)
                    shoot(nullptr);
            }
        g = keep;
    }
    // Ride the actual windlip with a short Z press. Record the board's changing
    // orientation as well as checking a paid, clean landing.
    {
        Game keep = g;
        g.restart();
        place(g.sim, W, W.xc(300), 300, 20, W.spineYaw(300));
        g.cam.ready = false;
        g.open = g.hudA = 1;
        float peak = 0;
        int step = 0;
        const char* names[] = {"22_takeoff", "23_rotate", "24_inverted", "25_spot", "26_recover"};
        for (int i = 0; i < 6 * 60; ++i)
            @autoreleasepool {
                Input q;
                Sim& s = g.sim;
                if (!s.air) {
                    q.steer = mx(-1, mn(1, wrapA(W.spineYaw(s.p.z + 10) - s.yaw) * 2));
                    q.jump = s.p.z > 318 && peak == 0;
                } else {
                    q.flip = s.airT > .08f && s.airT < .20f ? -1.f : 0.f;
                }
                g.tick(dt, q);
                peak = mx(peak, std::fabs(s.flip));
                if (step < 5 && s.air && peak >= (step == 4 ? 1.93f : step * .5f) * PI)
                    shoot(names[step++]);
                else if (peak > 0 && !s.air && s.groundT > .16f) {
                    shoot("27_touchdown");
                    break;
                } else if (i % 4 == 0)
                    shoot(nullptr);
            }
        if (step != 5 || g.sim.crashes || g.sim.trickScore <= 0 || g.sim.air) {
            fprintf(stderr, "error: flip proof reached %.2f radians, %d shots, %d falls, %ld points\n", peak, step,
                    g.sim.crashes, g.sim.trickScore);
            ok = false;
        }
        g = keep;
    }
    fprintf(stderr, "run: %.1f s, score %ld, %d of %d gates, %d falls, best %s\n", g.sim.clock, g.sim.score,
            g.sim.gatesHit, NGATE, g.sim.crashes, g.sim.bestName.c_str());
    g.best = {g.sim.score, g.sim.clock, false};
    g.boot(&W);
    g.mode = M_TITLE;
    g.titleA = 1;
    g.hudA = g.pauseA = g.resA = 0;
    g.modeT = 3;
    g.open = 1;
    ui.pad = &xbox;
    shoot("28_xbox");
    checkButtons({A_START});
    g.act(A_START);
    g.pause();
    g.titleA = 0;
    g.pauseA = 1;
    ui.focus = A_RESTART;
    shoot("29_xbox_pause");
    checkButtons({A_RESUME, A_RESTART, A_MUTE, A_FULL, A_QUIT});
    if (!ms.empty()) {
        std::vector<float> s = ms;
        std::sort(s.begin(), s.end());
        double sum = 0;
        for (float v : s)
            sum += v;
        fprintf(stderr,
                "GPU %dx%d, %zu frames over the course: mean %.2f  median %.2f  p95 %.2f  max %.2f ms   CPU encode and "
                "wait overhead %.2f ms\n",
                iw, ih, s.size(), sum / s.size(), s[s.size() / 2], s[s.size() * 95 / 100], s.back(),
                cpu / std::max(1, cn));
        for (int k = 0; k < 8; k++) {
            double q = 0;
            int n = 0;
            for (auto& p : byZ)
                if (p.first >= k * 180 && p.first < (k + 1) * 180) {
                    q += p.second;
                    n++;
                }
            if (n)
                fprintf(stderr, "  z %4d to %4d   %.2f ms\n", k * 180, (k + 1) * 180, q / n);
        }
    }
    return ok ? 0 : 1;
}

// ================================================================ --bench
// The live loop without a window: 60 Hz ticks against the real clock, frames pipelined through the ring, tiers adapting. Six
// one-second stretches spread down the course; the riding between them is simulated only and not timed.
static int bench(int dw, int dh) {
    static World W;
    static Renderer R;
    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
    if (!dev || !R.init(&W, dev)) {
        fprintf(stderr, "error: %s\n", dev ? R.err.c_str() : "no Metal device");
        return 1;
    }
    const int SEG = 6, PER = 60;
    id<MTLTexture> tgt[Renderer::RINGN];
    for (auto& t : tgt)
        t = R.tex2(F_OUT, dw, dh, false, MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
    static Game g;
    static UI ui;
    static Took rec[SEG * PER];
    Governor gov;
    gov.lock = gTier;
    ui.dev = dev;
    g.boot(&W);
    g.act(A_START);
    const float at[SEG] = {24, 300, 520, 760, 1010, 1220}, step = 1.f / 60;
    int frames = 0, ticks = 0, hist[NTIER] = {};
    double wall = 0;
    for (int k = 0; k < SEG; k++) {
        for (int i = 0; i < 9000 && g.sim.p.z < at[k] && g.mode == M_RIDE; i++)
            g.tick(step, autopilot(g.sim, true));
        const double t0 = nowS();
        double last = t0 - step, next = t0;
        const int f0 = frames;
        for (int i = 0; i < PER; i++)
            @autoreleasepool {
                const double t = nowS();
                g.tick((float)(t - last), autopilot(g.sim, true));
                last = t;
                ticks++;
                gov.feed(t, R.done.load(), R.turnMs.load());
                if (roomFor(R)) {
                    int w, h;
                    R.setTier(gov.lvl);
                    Renderer::budget(dw, dh, R.ql.scale, w, h);
                    if (!R.resize(w, h)) {
                        fprintf(stderr, "error: render targets\n");
                        return 1;
                    }
                    g.draw(ui, dw, dh, -1, -1);
                    id<MTLCommandBuffer> cb = [R.queue commandBuffer];
                    R.frame(cb, tgt[frames % Renderer::RINGN], g.sim, g.body, g.cam.out, g.simT(), g.wall, g.fade(),
                            ui.out);
                    submit(R, cb, nil, &rec[frames]);
                    hist[gov.lvl]++;
                    frames++;
                }
                next = std::max(next + step, nowS() - step);
                const double left = next - nowS();
                if (left > 0)
                    std::this_thread::sleep_for(std::chrono::duration<double>(left));
            }
        while (R.busy.load() > 0)
            std::this_thread::sleep_for(std::chrono::microseconds(200));
        const double el = nowS() - t0;
        wall += el;
        fprintf(stderr, "  z %6.1f  %3d frames in %.2f s  tier %d  %dx%d  %d tris\n", g.sim.p.z, frames - f0, el,
                gov.lvl, R.T.W, R.T.H, R.lastTris);
    }
    std::vector<float> a, b;
    for (int i = 0; i < frames; i++)
        if (rec[i].gpu >= 0) {
            a.push_back(rec[i].gpu);
            b.push_back(rec[i].turn);
        }
    if (a.empty()) {
        fprintf(stderr, "error: no frame completed\n");
        return 1;
    }
    auto line = [](const char* n, std::vector<float> v) {
        std::sort(v.begin(), v.end());
        double s = 0;
        for (float x : v)
            s += x;
        fprintf(stderr, "%-11s mean %.2f  median %.2f  p95 %.2f  max %.2f ms\n", n, s / v.size(), v[v.size() / 2],
                v[v.size() * 95 / 100], v.back());
    };
    fprintf(stderr, "bench: %d ticks, %d frames in %.2f s wall, %.1f frames/s, %.1f sim ticks/s\n", ticks, frames, wall,
            frames / wall, ticks / wall);
    line("GPU", a);
    line("turnaround", b);
    fprintf(stderr, "frames per tier:");
    for (int i = 0; i < NTIER; i++)
        fprintf(stderr, " %d", hist[i]);
    fprintf(stderr, "\n");
    return R.lost.load() ? 1 : 0;
}

// ================================================================ the window
static NSString *const kScore = @"bestScore", *const kTime = @"bestTime", *const kMute = @"muted",
                       *const kAdaptive = @"adaptiveQuality", *const kHideHUD = @"hideHUD",
                       *const kSkipRumble = @"skipVibration";
@interface GameView : MTKView
@end
@interface AppDelegate : NSObject <NSApplicationDelegate, NSWindowDelegate, MTKViewDelegate>
- (void)press:(unsigned short)code down:(BOOL)down again:(BOOL)again;
- (void)click;
- (void)hover;
- (void)letGo;
@property(nonatomic) NSPoint mouse;
@end
@implementation GameView
- (BOOL)acceptsFirstResponder {
    return YES;
}
- (BOOL)acceptsFirstMouse:(NSEvent*)e {
    return YES;
}
- (AppDelegate*)app {
    return (AppDelegate*)NSApp.delegate;
}
- (void)keyDown:(NSEvent*)e {
    if (e.modifierFlags & (NSEventModifierFlagCommand | NSEventModifierFlagControl)) {
        [super keyDown:e];
        return;
    }
    [self.app press:e.keyCode down:YES again:e.isARepeat];
}
- (void)keyUp:(NSEvent*)e {
    [self.app press:e.keyCode down:NO again:NO];
}
- (void)flagsChanged:(NSEvent*)e {
    if (e.modifierFlags & NSEventModifierFlagCommand)
        [self.app letGo];
    [super flagsChanged:e];
}
- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    for (NSTrackingArea* a in self.trackingAreas.copy)
        [self removeTrackingArea:a];
    [self addTrackingArea:[[NSTrackingArea alloc] initWithRect:NSZeroRect
                                                       options:NSTrackingMouseMoved | NSTrackingMouseEnteredAndExited |
                                                               NSTrackingActiveInKeyWindow | NSTrackingInVisibleRect
                                                         owner:self
                                                      userInfo:nil]];
}
- (void)track:(NSEvent*)e {
    NSPoint p = [self convertPointToBacking:[self convertPoint:e.locationInWindow fromView:nil]];
    self.app.mouse = NSMakePoint(p.x, self.drawableSize.height - p.y);
}
- (void)mouseMoved:(NSEvent*)e {
    [self track:e];
    [self.app hover];
}
- (void)mouseExited:(NSEvent*)e {
    self.app.mouse = NSMakePoint(-1, -1);
    [NSCursor.arrowCursor set];
}
- (void)mouseDown:(NSEvent*)e {
    [self track:e];
    [self.app click];
}
@end

@implementation AppDelegate {
    NSWindow* _win;
    GameView* _view;
    NSTextField* _wait;
    NSTextField* _notice;
    std::shared_ptr<replay::Job> _job;
    BOOL _quitAfterSave, _savingTall, _fixedTier;
    double _noticeUntil;
    World _world;
    Renderer _r;
    UI _ui;
    Game _g;
    SnowAudio _audio;
    GCController* _controller;
    ControllerHaptics* _rumble;
    NSMenuItem* _rumbleMenu;
    Pad _pad;
    BOOL _ready, _audioOn, _battery, _keys[128], _tap[128];
    double _last, _downAt[128], _power, _statT;
    int _dw, _dh, _ticks, _drawn, _gpuN;
    uint _seen;
    float _gpuSum, _turnSum;
    NSMenuItem *_adaptive, *_quality, *_hudMenu, *_meterMenu;
    Governor _gov;
    id _activity;
}
- (void)applicationDidFinishLaunching:(NSNotification*)n {
    // Command-line choices and benchmarks never depend on what was saved in the menus.
    NSUserDefaults* saved = NSUserDefaults.standardUserDefaults;
    _gov.lock = !gTierSet && !gRideSeconds && [saved boolForKey:kAdaptive] ? -1 : gTier;
    if (_gov.lock >= 0)
        _gov.lvl = _gov.lock;
    _fixedTier = _gov.lock >= 0 && (gTierSet || gRideSeconds);
    _g.showHUD = gRideSeconds || ![saved boolForKey:kHideHUD];
    [self buildMenu];
    _mouse = NSMakePoint(-1, -1);
    NSRect vis = NSScreen.mainScreen ? NSScreen.mainScreen.visibleFrame : NSMakeRect(0, 0, 1440, 900);
    CGFloat w = std::min<CGFloat>(1440, vis.size.width * .92), h = w * 9 / 16;
    if (h > vis.size.height * .92) {
        h = vis.size.height * .92;
        w = h * 16 / 9;
    }
    _win = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, w, h)
                                       styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                                                 NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable
                                         backing:NSBackingStoreBuffered
                                           defer:NO];
    _win.title = @"Downhill";
    _win.releasedWhenClosed = NO;
    _win.delegate = self;
    _win.minSize = NSMakeSize(880, 520);
    _win.collectionBehavior = NSWindowCollectionBehaviorFullScreenPrimary;
    _win.backgroundColor = [NSColor colorWithSRGBRed:.05 green:.085 blue:.14 alpha:1];
    _win.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
    [_win center];
    _wait = [NSTextField labelWithString:@"Raising the mountain"];
    _wait.font = [NSFont fontWithName:@"AvenirNext-Medium" size:17] ?: [NSFont systemFontOfSize:17];
    _wait.textColor = [NSColor colorWithWhite:1 alpha:.8];
    [_wait sizeToFit];
    [_wait setFrameOrigin:NSMakePoint((w - _wait.frame.size.width) * .5, h * .5)];
    _wait.autoresizingMask = NSViewMinXMargin | NSViewMaxXMargin | NSViewMinYMargin | NSViewMaxYMargin;
    [_win.contentView addSubview:_wait];
    [_win makeKeyAndOrderFront:nil];
    [NSApp activate];
    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
    if (!dev || ![dev supportsFamily:MTLGPUFamilyApple7]) {
        [self fatal:@"Downhill needs a Mac with Apple silicon."];
        return;
    }
    NSUserDefaults* d = NSUserDefaults.standardUserDefaults;
    _g.best = {(long)[d integerForKey:kScore], [d floatForKey:kTime], false};
    _g.muted = [d boolForKey:kMute];
    _g.autoReplay = !gRideSeconds && ![d boolForKey:@"skipHighlights"];
    if (gRideSeconds)
        _g.muted = true;
    _audio.start();
    _audioOn = YES;
    _ui.dev = dev;
    World* world = &_world;
    Renderer* r = &_r;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
      bool ok = r->init(world, dev);
      dispatch_async(dispatch_get_main_queue(), ^{
        if (ok)
            [self begin:dev];
        else
            [self fatal:[NSString stringWithUTF8String:r->err.c_str()]];
      });
    });
}
- (void)fatal:(NSString*)m {
    fprintf(stderr, "error: %s\n", m.UTF8String);
    NSAlert* a = [NSAlert new];
    a.messageText = @"Downhill cannot start";
    a.informativeText = m;
    [a runModal];
    [NSApp terminate:nil];
}
- (void)begin:(id<MTLDevice>)dev {
    _g.boot(&_world);
    _view = [[GameView alloc] initWithFrame:_win.contentView.bounds device:dev];
    _view.colorPixelFormat = F_OUT;
    _view.depthStencilPixelFormat = MTLPixelFormatInvalid;
    _view.framebufferOnly = YES;
    _view.preferredFramesPerSecond = 60;
    _view.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    _view.delegate = self;
    CGColorSpaceRef outputSpace = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    ((CAMetalLayer*)_view.layer).colorspace = outputSpace;
    CGColorSpaceRelease(outputSpace);
    [_wait removeFromSuperview];
    _wait = nil;
    [_win.contentView addSubview:_view];
    [_win makeFirstResponder:_view];
    _last = nowS();
    _ready = YES;
    if (gFullScreen)
        [_win toggleFullScreen:nil];
    if (gRideSeconds) {
        // Let macOS finish resizing and the renderer fill its caches before starting.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
          if (!NSApp.isActive || !self->_win.isKeyWindow) {
              fprintf(stderr, "Ride cancelled. The game needs a foreground window.\n");
              [NSApp terminate:nil];
              return;
          }
          self->_g.act(A_START);
          displayTimes.start = nowS();
          dispatch_after(dispatch_time(DISPATCH_TIME_NOW, gRideSeconds * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            self->_view.paused = YES;
            // Allow pending presentation handlers to drain.
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 4), dispatch_get_main_queue(), ^{
              fprintf(stderr, "ride: z %.1f, tier %d, %dx%d in %dx%d%s\n", self->_g.sim.p.z, self->_gov.lvl,
                      self->_r.T.W, self->_r.T.H, self->_dw, self->_dh,
                      displayTimes.interrupted ? " (interrupted)" : "");
              displayTimes.report();
              [NSApp terminate:nil];
            });
          });
        });
    }
    NSNotificationCenter* center = NSNotificationCenter.defaultCenter;
    for (NSString* name in @[
             GCControllerDidConnectNotification, GCControllerDidDisconnectNotification,
             GCControllerDidBecomeCurrentNotification
         ])
        [center addObserver:self selector:@selector(controllerChanged:) name:name object:nil];
    [self findControllerExcept:nil];
    _activity = [NSProcessInfo.processInfo beginActivityWithOptions:NSActivityUserInitiated | NSActivityLatencyCritical
                                                             reason:@"Playing"];
}
- (void)buildMenu {
    NSMenu* bar = [NSMenu new];
    auto sub = [&](NSString* t) {
        NSMenuItem* i = [bar addItemWithTitle:t action:nil keyEquivalent:@""];
        NSMenu* m = [[NSMenu alloc] initWithTitle:t];
        i.submenu = m;
        return m;
    };
    NSMenu* a = sub(@"Downhill");
    [a addItemWithTitle:@"About Downhill" action:@selector(orderFrontStandardAboutPanel:) keyEquivalent:@""];
    [a addItem:NSMenuItem.separatorItem];
    _rumbleMenu = [a addItemWithTitle:@"Controller Vibration" action:@selector(toggleRumble:) keyEquivalent:@""];
    _rumbleMenu.target = self;
    _rumbleMenu.state =
        [NSUserDefaults.standardUserDefaults boolForKey:kSkipRumble] ? NSControlStateValueOff : NSControlStateValueOn;
    [a addItem:NSMenuItem.separatorItem];
    [a addItemWithTitle:@"Hide Downhill" action:@selector(hide:) keyEquivalent:@"h"];
    NSMenuItem* o = [a addItemWithTitle:@"Hide Others" action:@selector(hideOtherApplications:) keyEquivalent:@"h"];
    o.keyEquivalentModifierMask = NSEventModifierFlagCommand | NSEventModifierFlagOption;
    [a addItem:NSMenuItem.separatorItem];
    [a addItemWithTitle:@"Quit Downhill" action:@selector(terminate:) keyEquivalent:@"q"];
    NSMenu* graphics = sub(@"Graphics");
    _adaptive = [graphics addItemWithTitle:@"Adaptive HD" action:@selector(changeQuality:) keyEquivalent:@"1"];
    _quality = [graphics addItemWithTitle:@"Maximum Detail" action:@selector(changeQuality:) keyEquivalent:@"2"];
    _adaptive.target = _quality.target = self;
    _adaptive.state = _gov.lock < 0 ? NSControlStateValueOn : NSControlStateValueOff;
    _quality.state = _gov.lock == 0 ? NSControlStateValueOn : NSControlStateValueOff;
    [graphics addItem:NSMenuItem.separatorItem];
    _hudMenu = [graphics addItemWithTitle:@"Show Riding HUD" action:@selector(toggleHUD:) keyEquivalent:@"j"];
    _hudMenu.target = self;
    _hudMenu.state = _g.showHUD ? NSControlStateValueOn : NSControlStateValueOff;
    _meterMenu = [graphics addItemWithTitle:@"Show Frame Rate" action:@selector(toggleMeter:) keyEquivalent:@"i"];
    _meterMenu.target = self;
    NSMenu* highlights = sub(@"Replay");
    auto automatic = [highlights addItemWithTitle:@"Play Highlight After Finish"
                                           action:@selector(toggleReplay:)
                                    keyEquivalent:@""];
    automatic.state = [NSUserDefaults.standardUserDefaults boolForKey:@"skipHighlights"] ? NSControlStateValueOff
                                                                                         : NSControlStateValueOn;
    automatic.target = self;
    [highlights addItem:NSMenuItem.separatorItem];
    auto folder = [highlights addItemWithTitle:@"Show Saved Replays" action:@selector(showReplays:) keyEquivalent:@""];
    folder.target = self;
    NSMenu* w = sub(@"Window");
    [w addItemWithTitle:@"Minimize" action:@selector(performMiniaturize:) keyEquivalent:@"m"];
    NSMenuItem* f = [w addItemWithTitle:@"Enter Full Screen" action:@selector(toggleFullScreen:) keyEquivalent:@"f"];
    f.keyEquivalentModifierMask = NSEventModifierFlagCommand | NSEventModifierFlagControl;
    [w addItemWithTitle:@"Close" action:@selector(performClose:) keyEquivalent:@"w"];
    NSApp.mainMenu = bar;
    NSApp.windowsMenu = w;
}
- (void)changeQuality:(NSMenuItem*)sender {
    _gov = Governor();
    _gov.lock = sender == _quality ? 0 : -1;
    if (_gov.lock >= 0)
        _gov.lvl = _gov.lock;
    _fixedTier = NO;
    _power = 0;
    [NSUserDefaults.standardUserDefaults setBool:_gov.lock < 0 forKey:kAdaptive];
    _adaptive.state = _gov.lock < 0 ? NSControlStateValueOn : NSControlStateValueOff;
    _quality.state = _gov.lock == 0 ? NSControlStateValueOn : NSControlStateValueOff;
}
- (void)toggleMeter:(NSMenuItem*)sender {
    sender.state = sender.state == NSControlStateValueOn ? NSControlStateValueOff : NSControlStateValueOn;
    meter.reset();
}
- (void)toggleHUD:(id)sender {
    _g.showHUD = !_g.showHUD;
    _hudMenu.state = _g.showHUD ? NSControlStateValueOn : NSControlStateValueOff;
    [NSUserDefaults.standardUserDefaults setBool:!_g.showHUD forKey:kHideHUD];
}
- (void)stopRumble {
    [_rumble cancel];
    _rumble = nil;
}
- (void)toggleRumble:(NSMenuItem*)sender {
    sender.state = sender.state == NSControlStateValueOn ? NSControlStateValueOff : NSControlStateValueOn;
    [self stopRumble];
    [NSUserDefaults.standardUserDefaults setBool:sender.state != NSControlStateValueOn forKey:kSkipRumble];
}
- (void)pauseRide {
    if (gRideSeconds && displayTimes.start > 0)
        displayTimes.interrupted = true;
    [self stopRumble];
    _g.pause();
}
// Controller callbacks, AppKit events and MTKView draws all run on the main queue.
- (void)useController:(GCController*)device {
    [self stopRumble];
    _controller.extendedGamepad.valueChangedHandler = nil;
    _controller = device;
    _pad.reset(readPad(device.extendedGamepad));
    _ui.pad = device ? padLabels(device) : nullptr;
    _ui.focus = A_RESUME;
    if (!device)
        return;
    device.handlerQueue = dispatch_get_main_queue();
    __weak AppDelegate* weakSelf = self;
    device.extendedGamepad.valueChangedHandler = ^(GCExtendedGamepad* p, GCControllerElement*) {
      AppDelegate* app = weakSelf;
      if (!app || p.controller != app->_controller)
          return;
      PadReport state = readPad(p);
      if (!NSApp.isActive || !app->_win.isKeyWindow)
          app->_pad.reset(state);
      else if (app->_pad.sample(state) && !app->_ui.pad)
          app->_ui.pad = padLabels(app->_controller);
    };
}
- (void)findControllerExcept:(GCController*)excluded {
    GCController* current = GCController.current;
    if (current != excluded && current.extendedGamepad) {
        [self useController:current];
        return;
    }
    for (GCController* device in GCController.controllers)
        if (device != excluded && device.extendedGamepad) {
            [self useController:device];
            return;
        }
}
- (void)controllerChanged:(NSNotification*)note {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{
          [self controllerChanged:note];
        });
        return;
    }
    GCController* device = note.object;
    if ([note.name isEqualToString:GCControllerDidDisconnectNotification]) {
        if (device == _controller) {
            if (_ui.pad || _pad.held || _pad.steer || _pad.brake || _pad.tuck)
                [self pauseRide];
            [self useController:nil];
            [self findControllerExcept:device];
        }
    } else if (device != _controller && device.extendedGamepad &&
               (!_controller || [note.name isEqualToString:GCControllerDidBecomeCurrentNotification])) {
        [self useController:device];
    }
}
- (void)windowDidBecomeKey:(NSNotification*)n {
    _pad.reset(readPad(_controller.extendedGamepad));
}
- (void)letGo {
    _pad.reset(readPad(_controller.extendedGamepad));
    memset(_keys, 0, sizeof _keys);
    memset(_tap, 0, sizeof _tap);
    memset(_downAt, 0, sizeof _downAt);
}
- (void)toggleReplay:(NSMenuItem*)sender {
    _g.autoReplay = sender.state != NSControlStateValueOn;
    sender.state = _g.autoReplay ? NSControlStateValueOn : NSControlStateValueOff;
    [NSUserDefaults.standardUserDefaults setBool:!_g.autoReplay forKey:@"skipHighlights"];
}
- (void)notice:(NSString*)text seconds:(double)duration {
    if (!_notice) {
        _notice = [NSTextField labelWithString:@""];
        _notice.autoresizingMask = NSViewMinXMargin | NSViewMaxXMargin | NSViewMinYMargin;
        _notice.font = [NSFont monospacedDigitSystemFontOfSize:14 weight:NSFontWeightMedium];
        _notice.textColor = NSColor.whiteColor;
        _notice.backgroundColor = [NSColor colorWithRed:.025 green:.06 blue:.11 alpha:.93];
        _notice.drawsBackground = YES;
        _notice.wantsLayer = YES;
        _notice.layer.cornerRadius = 8;
        _notice.layer.masksToBounds = YES;
        [_win.contentView addSubview:_notice];
    }
    _notice.stringValue = [NSString stringWithFormat:@"   %@   ", text];
    [_notice sizeToFit];
    NSSize bounds = _win.contentView.bounds.size;
    NSSize size = _notice.frame.size;
    _notice.frame =
        NSMakeRect(round((bounds.width - size.width) * .5), bounds.height - size.height - 22, size.width, size.height);
    _noticeUntil = nowS() + duration;
}
- (NSURL*)replaysFolder {
    NSFileManager* files = NSFileManager.defaultManager;
    NSURL* downloads = [files URLsForDirectory:NSDownloadsDirectory inDomains:NSUserDomainMask].firstObject;
    NSURL* dir = [downloads URLByAppendingPathComponent:@"Downhill Replays" isDirectory:YES];
    NSError* error = nil;
    if (!dir || ![files createDirectoryAtURL:dir withIntermediateDirectories:YES attributes:nil error:&error]) {
        [self notice:error.localizedDescription ?: @"Could not open Downloads" seconds:6];
        return nil;
    }
    return dir;
}
- (void)showReplays:(id)sender {
    NSURL* dir = [self replaysFolder];
    if (dir)
        [NSWorkspace.sharedWorkspace openURL:dir];
}
- (void)saveHighlight:(BOOL)tall {
    if (!_g.reel.best || (_g.mode != M_RESULTS && _g.mode != M_PAUSE))
        return;
    NSURL* dir = [self replaysFolder];
    if (!dir)
        return;
    NSDateFormatter* date = [NSDateFormatter new];
    date.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    date.dateFormat = @"yyyy-MM-dd HH.mm.ss.SSS";
    NSString* name = [NSString
        stringWithFormat:@"Halden - %@ - %@.mp4", [date stringFromDate:NSDate.date], tall ? @"Vertical" : @"Wide"];
    NSString* path = [dir URLByAppendingPathComponent:name].path;
    auto film = _g.reel.best;
    auto job = std::make_shared<replay::Job>();
    _job = job;
    _savingTall = tall;
    [self letGo];
    [self stopRumble];
    [self notice:@"Preparing replay…" seconds:1];
    // The main thread hands off the renderer until the worker returns it.
    // Job::write drains in-flight frames before changing targets.
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
      bool ok = job->write(self->_r, film, path, tall);
      dispatch_async(dispatch_get_main_queue(), ^{
        self->_job.reset();
        if (self->_quitAfterSave) {
            [NSApp replyToApplicationShouldTerminate:YES];
            return;
        }
        self->_g.reel.restoreTracks(self->_g.sim);
        [self letGo];
        self->_last = nowS();
        NSString* message =
            ok ? @"Saved in Downloads / Downhill Replays"
               : (job->cancel.load() ? @"Export canceled" : [NSString stringWithUTF8String:job->error.c_str()]);
        [self notice:message seconds:ok ? 4 : 6];
      });
    });
}
- (void)perform:(Act)a {
    if (_job)
        return;
    if (a == A_SAVE || a == A_PORTRAIT) {
        [self saveHighlight:a == A_PORTRAIT];
        return;
    }
    if (a == A_WATCH && _g.mode != M_TITLE && !_g.reel.best) {
        [self notice:@"Ride a clean turn or land a jump to unlock replay" seconds:2.6];
        return;
    }
    if (a == A_QUIT) {
        [NSApp terminate:nil];
        return;
    }
    if (a == A_FULL) {
        [_win toggleFullScreen:nil];
        return;
    }
    const Mode old = _g.mode;
    bool m = _g.muted;
    if (a == A_PAUSE)
        [self pauseRide];
    else
        _g.act(a);
    if (_controller && (old != _g.mode || a == A_RESTART))
        _pad.reset(readPad(_controller.extendedGamepad));
    if (_g.mode == M_RIDE && a != A_MUTE && a != A_NONE) {
        [NSCursor.arrowCursor set];
        [NSCursor setHiddenUntilMouseMoves:YES];
    }
    if (m != _g.muted)
        [NSUserDefaults.standardUserDefaults setBool:_g.muted forKey:kMute];
}
- (void)press:(unsigned short)c down:(BOOL)down again:(BOOL)again {
    if (_job) {
        if (c == 53 && down)
            _job->cancel.store(true);
        return;
    }
    if (c < 128) {
        _keys[c] = down;
        if (down && !again) {
            _tap[c] = YES;
            _downAt[c] = nowS();
        }
    }
    if (!down || again || !_ready || gRideSeconds)
        return;
    [self stopRumble];
    _ui.pad = nullptr;
    _pad.row = 0;
    if (_g.mode == M_REPLAY && (c == 36 || c == 76 || c == 49 || c == 53 || c == 9)) {
        [self perform:A_SKIP];
        return;
    }
    switch (c) {
    case 9:
        [self perform:A_WATCH];
        break;
    case 14:
        [self perform:A_SAVE];
        break;
    case 35:
        [self perform:A_PORTRAIT];
        break;
    case 36:
    case 76:
        if (_g.mode == M_PAUSE)
            [self perform:A_RESUME];
        else if (_g.mode != M_RESULTS || _g.modeT > .5f)
            [self perform:A_START];
        break; // Return, Enter
    case 49:
        if (_g.mode == M_TITLE || (_g.mode == M_RESULTS && _g.modeT > .9f))
            [self perform:A_START];
        break; // Space
    case 53:
        if (_g.mode == M_RIDE)
            [self perform:A_PAUSE];
        else if (_g.mode == M_PAUSE)
            [self perform:A_RESUME];
        else if (_win.styleMask & NSWindowStyleMaskFullScreen)
            [self perform:A_FULL];
        break; // Esc; from the title or results it leaves full screen
    case 15:
        [self perform:A_RESTART];
        break; // R
    case 46:
        [self perform:A_MUTE];
        break; // M
    }
}
- (void)click {
    if (gRideSeconds)
        return;
    [self stopRumble];
    _ui.pad = nullptr;
    _pad.row = 0;
    if (_ready && _g.mode != M_RIDE)
        [self perform:_ui.hitAt((float)_mouse.x, (float)_mouse.y)];
}
- (void)hover {
    if (_g.mode != M_RIDE) {
        _ui.pad = nullptr;
        _pad.row = 0;
    }
    if (_ready)
        [(_g.mode != M_RIDE && _ui.hitAt((float)_mouse.x, (float)_mouse.y) != A_NONE ? NSCursor.pointingHandCursor
                                                                                     : NSCursor.arrowCursor) set];
}
- (void)applicationDidResignActive:(NSNotification*)n {
    [self letGo];
    [self pauseRide];
}
- (void)windowDidResignKey:(NSNotification*)n {
    [self letGo];
    [self pauseRide];
}
- (void)windowDidMiniaturize:(NSNotification*)n {
    [self pauseRide];
}
- (void)windowDidChangeOcclusionState:(NSNotification*)n { // nothing to see: no frames, no sound, no GPU
    if (!_ready)
        return;
    BOOL seen = (_win.occlusionState & NSWindowOcclusionStateVisible) != 0;
    if (seen == !_view.paused)
        return;
    if (!seen) {
        [self letGo];
        [self pauseRide];
        if (_audioOn)
            _audio.update(0, 0, 0, false, 0, 0, false, false, false, (int)_g.mode, true);
    }
    _last = nowS();
    _view.paused = !seen;
}
// full rate only while riding in front; a trickle when another app has the keyboard
- (void)pace:(double)t {
    if (t > _power) {
        _power = t + 8;
        _battery = IOPSGetTimeRemainingEstimate() != kIOPSTimeRemainingUnlimited;
        const int finest = NSProcessInfo.processInfo.lowPowerModeEnabled ? 5 : _battery ? 3 : 0;
        _gov.limit(_fixedTier ? 0 : finest);
    }
    NSInteger f = !(NSApp.isActive && _win.isKeyWindow)      ? 10
                  : _g.mode == M_RIDE || _g.mode == M_REPLAY ? 60
                  : _battery || _g.mode == M_PAUSE           ? 30
                                                             : 60;
    if (_view.preferredFramesPerSecond != f)
        _view.preferredFramesPerSecond = f;
}
- (void)stats:(double)t {
    const uint d = _r.done.load();
    if (d != _seen) {
        _seen = d;
        _gpuN++;
        _gpuSum += _r.gpuMs.load();
        _turnSum += _r.turnMs.load();
    }
    if (_statT <= 0)
        _statT = t;
    const double el = t - _statT;
    if (el < 2)
        return;
    const float n = (float)std::max(1, _gpuN);
    fprintf(stderr,
            "%.1f submitted/s  %.1f ticks/s  GPU %.2f ms  turnaround %.2f ms  tier %d  %dx%d in %dx%d  %d tris\n",
            _drawn / el, _ticks / el, _gpuSum / n, _turnSum / n, _gov.lvl, _r.T.W, _r.T.H, _dw, _dh, _r.lastTris);
    _statT = t;
    _drawn = _ticks = _gpuN = 0;
    _gpuSum = _turnSum = 0;
}
- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication*)sender {
    if (!_job)
        return NSTerminateNow;
    _quitAfterSave = YES;
    _job->cancel.store(true);
    return NSTerminateLater;
}
- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication*)a {
    return YES;
}
- (void)applicationWillTerminate:(NSNotification*)n {
    [self stopRumble];
    _controller.extendedGamepad.valueChangedHandler = nil;
    [NSNotificationCenter.defaultCenter removeObserver:self];
    if (_audioOn)
        _audio.stop();
    _audioOn = NO;
}
- (void)mtkView:(MTKView*)v drawableSizeWillChange:(CGSize)s {
}
- (void)drawInMTKView:(MTKView*)v {
    if (!_ready)
        return;
    double t = nowS();
    if (_job) {
        if (_pad.taps & PadReport::Back)
            _job->cancel.store(true);
        if (_noticeUntil < t + .90) {
            NSString* escape = _ui.pad == &playstation ? @"Circle" : _ui.pad ? @"B" : @"Esc";
            NSString* progress =
                [NSString stringWithFormat:@"Saving %@   %d%%    ·    %@ to cancel", _savingTall ? @"9:16" : @"16:9",
                                           _job->progress.load(), escape];
            [self notice:_job->cancel.load() ? @"Canceling export…" : progress seconds:1];
        }
        return;
    }
    if (_notice && _noticeUntil < t) {
        [_notice removeFromSuperview];
        _notice = nil;
    }
    float dt = (float)(t - _last);
    _last = t;
    [self pace:t];
    _ticks++;
    // A tap that came and went between two ticks still counts, and steers for at least 75 ms. With both ways held, the later key wins.
    const BOOL *K = _keys, *P = _tap;
    const double* A = _downAt;
    auto on = [=](int c) { return K[c] || P[c]; };
    auto turn = [=](int c) { return K[c] || P[c] || t - A[c] < .075; };
    Input in;
    const bool lf = turn(123) || turn(0), rt = turn(124) || turn(2);
    in.steer = lf && rt ? (std::max(A[124], A[2]) > std::max(A[123], A[0]) ? 1.f : -1.f) : rt ? 1.f : lf ? -1.f : 0.f;
    in.up = on(126) || on(13);
    in.brake = on(125) || on(1);
    in.jump = on(49);
    // Physical Z and X keys. Ignore a simultaneous pair rather than starting a second trick.
    in.flip = float(on(7)) - float(on(6));
    if (!gRideSeconds && _controller && NSApp.isActive && _win.isKeyWindow) {
        Act a = _pad.frame(_g.mode, _g.modeT, in);
        if (a != A_NONE)
            [self perform:a];
        if (_job)
            return; // A controller save can hand off the renderer on this tick.
        _ui.focus = Pad::rows[_pad.row];
    }
    if (gRideSeconds)
        in = autopilot(_g.sim, true);
    Mode before = _g.mode;
    const bool fin = _g.tick(dt, in);
    if (before != _g.mode) {
        if (_controller)
            _pad.reset(readPad(_controller.extendedGamepad));
        [self letGo];
    }
    memset(_tap, 0, sizeof _tap);
    if (fin && !gRideSeconds) {
        [self stopRumble];
        const Sim& s = _g.sim;
        bool fresh = s.score > _g.best.score;
        if (fresh) {
            _g.best = {s.score, s.clock, true};
            NSUserDefaults* d = NSUserDefaults.standardUserDefaults;
            [d setInteger:s.score forKey:kScore];
            [d setFloat:s.clock forKey:kTime];
        } else
            _g.best.fresh = false;
    }
    const Sim& s = _g.sim;
    const Pulse& p = _g.heard;
    if (!gRideSeconds && (p.hit || p.landing > 0) && _g.mode == M_RIDE && s.phase == RIDE && _ui.pad &&
        _rumbleMenu.state == NSControlStateValueOn && NSApp.isActive && _win.isKeyWindow && _controller.haptics) {
        if (!_rumble)
            _rumble = [[ControllerHaptics alloc] initWithDevice:_controller.haptics];
        [_rumble impact:p.landing collision:p.hit];
    }
    if (_g.mode == M_REPLAY)
        replay::sound(_audio, _g.playback, _g.muted);
    else {
        _audio.snow(s.snow.x, s.snow.y);
        _audio.update(s.phase == READY ? 0 : s.spd, s.air ? 0 : mx(-1, mn(1, _g.body.lean / .92f)), _g.body.brake,
                      s.air, s.air ? mx(0, s.height) : 0, p.landing, p.hit, p.gate, p.finish, (int)_g.mode, _g.muted);
    }
    int dw = (int)v.drawableSize.width, dh = (int)v.drawableSize.height;
    if (dw < 16 || dh < 16)
        return;
    if (dw != _dw || dh != _dh) {
        _dw = dw;
        _dh = dh;
        _r.windowChanged();
    }
    if (v.preferredFramesPerSecond >= 60)
        _gov.feed(t, _r.done.load(), _r.turnMs.load());
    if (gStats)
        [self stats:t];
    if (!roomFor(_r))
        return; // the GPU is still busy: the ride has already moved on, only this picture is skipped
    int w, h;
    _r.setTier(_gov.lvl);
    Renderer::budget(dw, dh, _r.ql.scale, w, h);
    if (!_r.resize(w, h)) {
        _ready = NO;
        [self fatal:@"The GPU is out of memory."];
        return;
    }
    id<CAMetalDrawable> dr = v.currentDrawable;
    if (!dr)
        return;
    _g.draw(_ui, dw, dh, (float)_mouse.x, (float)_mouse.y);
    if (_meterMenu.state == NSControlStateValueOn) {
        _ui.frameRate(meter.rate(), _r.T.W, _r.T.H);
        [dr addPresentedHandler:^(id<MTLDrawable> d) {
          meter.record(d.presentedTime);
        }];
    }
    id<MTLCommandBuffer> cb = [_r.queue commandBuffer];
    if (!cb)
        return;
    _g.render(_r, cb, dr.texture, _ui.out);
    if (gRideSeconds && displayTimes.start > 0 && t - displayTimes.start >= 1)
        [dr addPresentedHandler:^(id<MTLDrawable> d) {
          displayTimes.record(d.presentedTime);
        }];
    submit(_r, cb, dr, nullptr);
    _drawn++;
}
@end

int main(int argc, const char** argv) {
    @autoreleasepool {
        for (int i = 1; i < argc; i++) {
            if (!strcmp(argv[i], "--adaptive"))
                gTier = -1, gTierSet = true;
            if (!strcmp(argv[i], "--fullscreen"))
                gFullScreen = true;
            if (!strcmp(argv[i], "--ride-bench")) {
                if (i + 1 == argc || (gRideSeconds = atoi(argv[++i])) < 3 || gRideSeconds > 70) {
                    fprintf(stderr, "usage: Downhill --ride-bench SECONDS (3 to 70) [--fullscreen]\n");
                    return 2;
                }
                gStats = true;
            }
            if (!strcmp(argv[i], "--stats"))
                gStats = true;
            if (!strcmp(argv[i], "--tier") && i + 1 < argc)
                gTier = std::max(0, std::min(NTIER - 1, atoi(argv[i + 1]))), gTierSet = true;
        }
        for (int i = 1; i < argc; i++) {
            if (!strcmp(argv[i], "--bench"))
                return bench(1600, 900);
            if (!strcmp(argv[i], "--bench-hd"))
                return bench(1920, 1080);
            if (!strcmp(argv[i], "--test"))
                return selfTest();
            if (!strcmp(argv[i], "--highlight")) {
                if (i + 1 >= argc) {
                    fprintf(stderr, "usage: Downhill --highlight FILE.mp4 [--vertical]\n");
                    return 2;
                }
                return highlight(argv[i + 1], i + 2 < argc && !strcmp(argv[i + 2], "--vertical"));
            }
            if (!strcmp(argv[i], "--proof")) {
                if (i + 1 >= argc) {
                    fprintf(stderr, "usage: Downhill --proof OUTPUTDIR\n");
                    return 2;
                }
                return proof(argv[i + 1]);
            }
        }
        NSApplication* app = [NSApplication sharedApplication];
        app.activationPolicy = NSApplicationActivationPolicyRegular;
        static AppDelegate* d;
        d = [AppDelegate new];
        app.delegate = d;
        [app run];
    }
    return 0;
}
