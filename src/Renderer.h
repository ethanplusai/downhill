// DOWNHILL - Metal host: launch bakes, per-frame culling and encoding, adaptive resolution.
#pragma once
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <CoreGraphics/CoreGraphics.h>
#import <CoreText/CoreText.h>
#include <mach-o/dyld.h>
#include <atomic>
#include <chrono>
#include <functional>
#include <mutex>
#include <thread>
#include "Rider.h"

static double nowS() {
    return std::chrono::duration<double>(std::chrono::steady_clock::now().time_since_epoch()).count();
}
static const MTLPixelFormat F_OUT = MTLPixelFormatBGRA8Unorm, F_HDR = MTLPixelFormatRGBA16Float,
                            F_DEP = MTLPixelFormatDepth32Float;

struct UIBatch {
    std::vector<UIQ> q;
    id<MTLTexture> atlas = nil;
};

// What a frame may spend. The picture is never drawn below 1280x720: geometry, powder and filter taps give way first, and every tier keeps
// 4x multisampling. Smaller windows are drawn at their own full size.
struct Quality {
    float scale;              // internal resolution, against 1600x900
    int lite;                 // lighter shaders
    float lod;                // distances at which timber meshes give way to portraits
    int farLod, splat, grain; // distant sheet; every nth powder splat and grain
    int rs, first;            // rider sun map half size; first terrain level (1 drops the 7 cm cells)
    float cost;               // estimated relative GPU time, used only to predict a step
};
static const Quality TIERS[] = {{1.20f, 0, 1.15f, 0, 1, 1, 0, 0, 10.6f}, {1.10f, 0, 1.05f, 0, 1, 1, 0, 0, 9.2f},
                                {1.0f, 0, 1.0f, 0, 1, 1, 0, 0, 8.0f},    {1.0f, 0, .85f, 1, 2, 1, 0, 0, 7.2f},
                                {.94f, 0, .78f, 1, 2, 1, 0, 0, 6.4f},    {.90f, 1, .72f, 1, 2, 1, 1, 0, 5.0f},
                                {.87f, 1, .66f, 1, 3, 1, 1, 0, 4.6f},    {.83f, 1, .60f, 2, 3, 2, 1, 0, 4.1f},
                                {.80f, 1, .54f, 2, 4, 2, 1, 1, 3.7f}};
static const int NTIER = sizeof(TIERS) / sizeof(Quality), TIER_FULL = 2;

// Picks the tier from measured frame turnaround: straight down to what should fit, one careful step at a time back up.
struct Governor {
    int lvl = 3, best = 0, lock = -1, skip = 0, fails = 0;
    uint seen = 0;
    double hold = 0, upAt = -1e9;
    std::vector<float> w;
    void go(int l) {
        lvl = l;
        w.clear();
        skip = 3;
    } // the next few results still belong to the old tier
    // The finest tier the power source allows. It holds a locked tier back too, until power returns.
    void limit(int finest) {
        best = finest;
        if (lock >= 0)
            lvl = std::min(std::max(lock, best), NTIER - 1);
        else if (lvl < best)
            go(best);
    }
    float pct(float q, size_t last) const {
        std::vector<float> s(w.end() - (long)std::min(last, w.size()), w.end());
        size_t k = std::min(s.size() - 1, (size_t)(s.size() * q));
        std::nth_element(s.begin(), s.begin() + (long)k, s.end());
        return s[k];
    }
    void feed(double now, uint seq, float ms) {
        if (lock >= 0) {
            limit(best);
            return;
        }
        if (lvl < best) {
            go(best);
            return;
        }
        if (seq == seen)
            return;
        seen = seq;
        if (ms <= 0)
            return;
        if (skip > 0) {
            skip--;
            return;
        }
        w.push_back(ms);
        if (w.size() > 48)
            w.erase(w.begin());
        size_t n = w.size();
        if (n < 7)
            return;
        float med = pct(.5f, 9);
        if (lvl < NTIER - 1 && (med > 22 || (n >= 18 && pct(.5f, 18) > 14.6f))) {
            int l = lvl + 1;
            while (l < NTIER - 1 && med * TIERS[l].cost / TIERS[lvl].cost > 13)
                l++;
            if (now - upAt < 8)
                fails = std::min(fails + 1, 5);
            hold = now + 4 * (1 << fails);
            go(l);
            return;
        }
        if (lvl > best && n >= 40 &&
            now > hold) { // the longer wait covers a GPU that has clocked itself down and only looks busy
            float p = pct(.8f, 48);
            if (p * TIERS[lvl - 1].cost / TIERS[lvl].cost < 11.5f || (p < 13.2f && now > hold + 10)) {
                if (now - upAt > 20 && fails > 0)
                    fails--;
                upAt = now;
                hold = now + 1;
                go(lvl - 1);
            }
        }
    }
};

struct Renderer {
    id<MTLDevice> dev;
    id<MTLCommandQueue> queue;
    id<MTLLibrary> lib;
    std::string err;
    World* W = nullptr;
    FrameU base;
    V3 sun, sunF;
    struct Pipes {
        id<MTLRenderPipelineState> ter, far, sky, tree, imp, rider, grain, flake, fin;
        id<MTLComputePipelineState> pow, light, shaft;
    } pipe[2]; // full, lite
    id<MTLRenderPipelineState> pUp, pUI, pTreeSh, pTerSh, pImpB, pShade;
    id<MTLComputePipelineState> kSky, kGClr;
    id<MTLComputePipelineState> kWide, kFarV, kFarB, kClear, kStamp, kMip, kSplat, kRes, kOcc, kGrains, kRidSh, kDown,
        kBlur;
    id<MTLDepthStencilState> dWrite, dRead, dShadow;
    id<MTLTexture> tC, tCN, tPack, tW, tFC, tTL, tFb, tNT, tBG, tSM, tTrail, tTrailLv[TRAIL_MIPS + 1], tRS[2], tWM, tSky,
        tShade, tImA, tImB, vDens, vLight, vOcc;
    F4 impDim[6]; // portrait half width, foot, top
    id<MTLBuffer> bPatchI, bFarV, bMV, bMI, bGrid, bGrain;
    struct FarLod {
        id<MTLBuffer> b;
        int bands = 0, cs = 1, rs = 1;
    } farLod[3];
    struct MR {
        uint32_t v, i, n;
    };
    std::vector<MR> mr;
    std::mutex errLock;
    enum {
        L0 = 0,
        L1 = 6,
        R0 = 12,
        R1 = 15,
        PROPS = 18,
        NMESH = 19,
        IMP = 19,
        NBUCKET = 20
    }; // the last bucket holds portraits, which have no mesh
    static const int COLS = 2048, ROWS = 720, SECT = 32, RINGN = 3, MAXSPLAT = 170000, MAXGRAIN = 28000, FLAKES = 1500;
    struct Slot {
        id<MTLBuffer> patch, inst, prim, em, cum, ui, tiles;
    } slot[RINGN];
    int ring = 0;
    size_t instCap = 0;
    struct Targets {
        int W = 0, H = 0, S = 0;
        id<MTLTexture> msC, msD, hdr, dep, pow, b0, b1, c0, c1, ldr;
    } T;
    std::vector<Targets> pool;
    Quality ql = TIERS[TIER_FULL];
    // frames handed to the GPU and not yet finished. Callers keep this below RINGN, so a slot is never written while it is being read
    std::atomic<int> busy{0};
    std::atomic<uint> done{0};
    std::atomic<float> gpuMs{0}, turnMs{0};
    std::atomic<double> lastEnd{0};
    std::atomic<bool> lost{false};
    bool trailInit = false;
    int tox = 0, toz = 0, frameNo = 0;
    float lit = 1;
    V3 lastCam{};
    double lastT = 0;
    int lastTris = 0;
    std::vector<TInst> bucket[NBUCKET], forest;

    // ------------------------------------------------ helpers
    bool fail(const std::string& s, NSError* e = nil) {
        std::lock_guard<std::mutex> g(errLock);
        if (!err.empty())
            return false;
        err = s;
        if (e)
            err += std::string(": ") + e.localizedDescription.UTF8String;
        return false;
    }
    id<MTLTexture> tex2(MTLPixelFormat f, int w, int h, bool mips, MTLTextureUsage u,
                        MTLStorageMode m = MTLStorageModePrivate) {
        MTLTextureDescriptor* d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:f
                                                                                     width:(NSUInteger)w
                                                                                    height:(NSUInteger)h
                                                                                 mipmapped:mips];
        d.usage = u;
        d.storageMode = m;
        return [dev newTextureWithDescriptor:d];
    }
    id<MTLTexture> tex3(MTLPixelFormat f, int x, int y, int z, MTLStorageMode m) {
        MTLTextureDescriptor* d = [MTLTextureDescriptor new];
        d.textureType = MTLTextureType3D;
        d.pixelFormat = f;
        d.width = x;
        d.height = y;
        d.depth = z;
        d.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        d.storageMode = m;
        return [dev newTextureWithDescriptor:d];
    }
    static void put(id<MTLTexture> t, const void* p, size_t row, int lv = 0) {
        [t replaceRegion:MTLRegionMake2D(0, 0, std::max<NSUInteger>(1, t.width >> lv),
                                         std::max<NSUInteger>(1, t.height >> lv))
             mipmapLevel:(NSUInteger)lv
               withBytes:p
             bytesPerRow:row];
    }
    id<MTLBuffer> buf(const void* p, size_t n) {
        return p ? [dev newBufferWithBytes:p length:n options:MTLResourceStorageModeShared]
                 : [dev newBufferWithLength:n options:MTLResourceStorageModeShared];
    }
    static void d1(id<MTLComputeCommandEncoder> e, id<MTLComputePipelineState> p, NSUInteger n) {
        [e setComputePipelineState:p];
        [e dispatchThreads:MTLSizeMake(n, 1, 1)
            threadsPerThreadgroup:MTLSizeMake(std::min<NSUInteger>(p.maxTotalThreadsPerThreadgroup, 256), 1, 1)];
    }
    static void d2(id<MTLComputeCommandEncoder> e, id<MTLComputePipelineState> p, NSUInteger w, NSUInteger h) {
        [e setComputePipelineState:p];
        [e dispatchThreads:MTLSizeMake(w, h, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
    }
    static void d3(id<MTLComputeCommandEncoder> e, id<MTLComputePipelineState> p, NSUInteger x, NSUInteger y,
                   NSUInteger z) {
        [e setComputePipelineState:p];
        [e dispatchThreads:MTLSizeMake(x, y, z) threadsPerThreadgroup:MTLSizeMake(8, 4, 4)];
    }
    id<MTLFunction> func(NSString* n, int lite) { // specialised for the full or the lighter picture
        MTLFunctionConstantValues* c = [MTLFunctionConstantValues new];
        int v = lite;
        [c setConstantValue:&v type:MTLDataTypeInt atIndex:0];
        NSError* e = nil;
        id<MTLFunction> f = [lib newFunctionWithName:n constantValues:c error:&e];
        if (!f)
            fail(std::string("function ") + n.UTF8String, e);
        return f;
    }
    id<MTLComputePipelineState> kern(NSString* n, int lite = 0) {
        id<MTLFunction> f = func(n, lite);
        NSError* e = nil;
        id<MTLComputePipelineState> p = f ? [dev newComputePipelineStateWithFunction:f error:&e] : nil;
        if (!p)
            fail(std::string("kernel ") + n.UTF8String, e);
        return p;
    }
    id<MTLRenderPipelineState> rend(NSString* v, NSString* f, MTLPixelFormat col, MTLPixelFormat dep, int ms, int blend,
                                    bool a2c, int lite = 0) { // blend: 1 premultiplied, 2 multiply
        MTLRenderPipelineDescriptor* d = [MTLRenderPipelineDescriptor new];
        d.vertexFunction = func(v, lite);
        d.fragmentFunction = f ? func(f, lite) : nil;
        d.colorAttachments[0].pixelFormat = col;
        d.depthAttachmentPixelFormat = dep;
        d.rasterSampleCount = (NSUInteger)ms;
        d.alphaToCoverageEnabled = a2c;
        if (blend == 2) {
            auto c = d.colorAttachments[0];
            c.blendingEnabled = YES;
            c.sourceRGBBlendFactor = MTLBlendFactorZero;
            c.sourceAlphaBlendFactor = MTLBlendFactorZero;
            c.destinationRGBBlendFactor = MTLBlendFactorSourceColor;
            c.destinationAlphaBlendFactor = MTLBlendFactorSourceAlpha;
        } else if (blend) {
            auto c = d.colorAttachments[0];
            c.blendingEnabled = YES;
            c.sourceRGBBlendFactor = MTLBlendFactorOne;
            c.sourceAlphaBlendFactor = MTLBlendFactorOne;
            c.destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
            c.destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
        }
        NSError* e = nil;
        id<MTLRenderPipelineState> p = d.vertexFunction ? [dev newRenderPipelineStateWithDescriptor:d error:&e] : nil;
        if (!p)
            fail(std::string("pipeline ") + v.UTF8String, e);
        return p;
    }
    static std::string slurp(NSString* p) {
        NSData* d = p ? [NSData dataWithContentsOfFile:p] : nil;
        return d ? std::string((const char*)d.bytes, d.length) : std::string();
    }
    static std::string source(const char* name) {
        NSString* n = [NSString stringWithUTF8String:name];
        NSMutableArray<NSString*>* dirs = [NSMutableArray array];
        NSString* r = NSBundle.mainBundle.resourcePath;
        if (r)
            [dirs addObject:r];
        char ep[4096];
        uint32_t en = sizeof ep;
        if (_NSGetExecutablePath(ep, &en) == 0) {
            NSString* d = [[[NSString stringWithUTF8String:ep] stringByResolvingSymlinksInPath]
                stringByDeletingLastPathComponent];
            [dirs addObject:d];
            [dirs addObject:[d stringByAppendingPathComponent:@"../Resources"]];
        }
        [dirs addObject:@"."];
        for (NSString* d in dirs) {
            std::string s = slurp([d stringByAppendingPathComponent:n]);
            if (!s.empty())
                return s;
        }
        return "";
    }
    static F4 tInstRot(const Tree& t) { return {std::cos(t.yaw), std::sin(t.yaw), t.tx, t.tz}; }
    static TInst tInst(const Tree& t, float fade) {
        uint h = hashu((uint)(int)(t.x * 131) ^ hashu((uint)(int)(t.z * 57)));
        return {{t.x, t.y, t.z, t.s}, tInstRot(t), {u01(h), fade, t.H, (float)t.var}};
    }

    // ------------------------------------------------ launch
    bool init(World* w, id<MTLDevice> d) {
        double t0 = nowS();
        W = w;
        dev = d;
        queue = [dev newCommandQueue];
        memset(&base, 0, sizeof base);
        __block std::vector<Mesh> meshes(NMESH);
        __block Bake bough;
        __block std::vector<__fp16> tile, fbm;
        const int TN = 1024, FN2 = 512;
        dispatch_group_t g = dispatch_group_create();
        dispatch_queue_t q = dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0);
        w->buildCourse();
        dispatch_group_async(g, q, ^{
          w->buildRange();
        });
        dispatch_group_async(g, q, ^{
          bough = makeBough();
        });
        dispatch_group_async(g, q, ^{
          tile = makeSnowTile(TN);
          fbm = makeFbm(FN2);
        });
        for (int m = 0; m < PROPS; m++)
            dispatch_group_async(g, q, ^{
              if (m < R0) {
                  int v = m % 6;
                  meshes[m] = makeTree(m >= L1, v == 4 ? GHOST : v == 5 ? SNAG : FIR, 50 + v, TREE_H[v], TREE_W[v]);
              } else if (m < R1)
                  meshes[m] = makeRock(900 + (m - R0) * 17, 44, 64);
              else
                  meshes[m] = makeRock(900 + (m - R1) * 17, 18, 26);
            });
        std::string a = source("Shared.metal"), b = source("Shaders.metal");
        if (a.empty() || b.empty())
            return fail("Shared.metal / Shaders.metal not found in Contents/Resources, beside the executable, or in "
                        "the working directory");
        if (w->C.empty()) {
            w->buildSurface();
            w->plantNear();
        }
        NSError* e = nil;
        MTLCompileOptions* o = [MTLCompileOptions new];
        o.languageVersion = MTLLanguageVersion3_0;
        lib = [dev newLibraryWithSource:[NSString stringWithUTF8String:(a + "\n" + b).c_str()] options:o error:&e];
        if (!lib)
            return fail("shader compile", e);
        MTLPixelFormat no = MTLPixelFormatInvalid;
        std::vector<std::function<void()>>
            jobs; // both builds of every pipeline up front, side by side: nothing compiles during play
        for (int v = 0; v < 2; v++) {
            Pipes* p = &pipe[v];
            const int ms = 4;
            jobs.push_back([=] { p->imp = rend(@"impV", @"impF", F_HDR, F_DEP, ms, 0, false, v); });
            jobs.push_back([=] { p->shaft = kern(@"shafts", v); });
            jobs.push_back([=] { p->rider = rend(@"riderV", @"riderF", F_HDR, F_DEP, ms, 0, true, v); });
            jobs.push_back([=] { p->tree = rend(@"treeV", @"treeF", F_HDR, F_DEP, ms, 0, false, v); });
            jobs.push_back([=] { p->ter = rend(@"terrainV", @"terrainF", F_HDR, F_DEP, ms, 0, false, v); });
            jobs.push_back([=] { p->far = rend(@"farV", @"farF", F_HDR, F_DEP, ms, 0, false, v); });
            jobs.push_back([=] { p->sky = rend(@"skyV", @"skyF", F_HDR, F_DEP, ms, 0, false, v); });
            jobs.push_back([=] { p->grain = rend(@"grainV", @"grainF", F_HDR, F_DEP, ms, 1, false, v); });
            jobs.push_back([=] { p->flake = rend(@"flakeV", @"grainF", F_HDR, F_DEP, ms, 1, false, v); });
            jobs.push_back([=] { p->fin = rend(@"finalV", @"finalF", F_OUT, no, 1, 0, false, v); });
            jobs.push_back([=] { p->pow = kern(@"powder", v); });
            jobs.push_back([=] { p->light = kern(@"lightVol", v); });
        }
        jobs.push_back([=] {
            pUp = rend(@"skyV", @"upF", F_OUT, no, 1, 0, false);
            pUI = rend(@"uiV", @"uiF", F_OUT, no, 1, 1, false);
        });
        jobs.push_back([=] {
            pTreeSh = rend(@"treeShV", @"treeShF", no, MTLPixelFormatDepth16Unorm, 1, 0, false);
            pTerSh = rend(@"terShV", nil, no, MTLPixelFormatDepth16Unorm, 1, 0, false);
        });
        jobs.push_back([=] {
            kWide = kern(@"wideBake");
            kFarV = kern(@"farVerts");
        });
        jobs.push_back([=] { kFarB = kern(@"farBake"); });
        jobs.push_back([=] {
            kClear = kern(@"trailClear");
            kStamp = kern(@"trailStamp");
            kMip = kern(@"trailMip");
        });
        jobs.push_back([=] {
            kSplat = kern(@"splat");
            kRes = kern(@"resolveDens");
            kOcc = kern(@"occupancy");
        });
        jobs.push_back([=] {
            kGrains = kern(@"grains");
            kDown = kern(@"bloomDown");
            kBlur = kern(@"blurK");
        });
        jobs.push_back([=] { kRidSh = kern(@"riderShadow"); });
        jobs.push_back([=] {
            kSky = kern(@"skyBake");
            kGClr = kern(@"gridClear");
            pShade = rend(@"shadeV", @"shadeF", MTLPixelFormatR8Unorm, no, 1, 2, false);
        });
        jobs.push_back([=] {
            MTLRenderPipelineDescriptor* x = [MTLRenderPipelineDescriptor new];
            x.vertexFunction = func(@"impBakeV", 0);
            x.fragmentFunction = func(@"impBakeF", 0);
            x.colorAttachments[0].pixelFormat = x.colorAttachments[1].pixelFormat = MTLPixelFormatRGBA8Unorm;
            x.depthAttachmentPixelFormat = F_DEP;
            NSError* er = nil;
            pImpB =
                x.vertexFunction && x.fragmentFunction ? [dev newRenderPipelineStateWithDescriptor:x error:&er] : nil;
            if (!pImpB)
                fail("pipeline impBake", er);
        });
        par((int)jobs.size(), [&](int i) { jobs[(size_t)i](); });
        if (!err.empty())
            return false;
        auto ds = [&](MTLCompareFunction f, BOOL wr) {
            MTLDepthStencilDescriptor* x = [MTLDepthStencilDescriptor new];
            x.depthCompareFunction = f;
            x.depthWriteEnabled = wr;
            return [dev newDepthStencilStateWithDescriptor:x];
        };
        dWrite = ds(MTLCompareFunctionGreaterEqual, YES);
        dRead = ds(MTLCompareFunctionGreaterEqual, NO);
        dShadow = ds(MTLCompareFunctionLess, YES);
        dispatch_group_wait(g, DISPATCH_TIME_FOREVER);
        if (w->farT.empty())
            w->plantFar();
        meshes[PROPS] = makeProps(*w);
        fprintf(stderr, "world ready %.2fs  %zu + %zu trees\n", nowS() - t0, w->nearT.size(), w->farT.size());
        upload(meshes, bough, tile, TN, fbm, FN2);
        if (!err.empty())
            return false;
        setupSun();
        bake();
        if (!err.empty())
            return false;
        fprintf(stderr, "startup %.2fs on %s, GPU memory %.2f GB\n", nowS() - t0, dev.name.UTF8String,
                dev.currentAllocatedSize / 1e9);
        return true;
    }
    void upload(std::vector<Mesh>& M, const Bake& bough, const std::vector<__fp16>& tile, int TN,
                const std::vector<__fp16>& fbm, int FN2) {
        const Geo& G = W->G;
        const MTLTextureUsage R = MTLTextureUsageShaderRead, RW = R | MTLTextureUsageShaderWrite;
        const MTLStorageMode S = MTLStorageModeShared;
        tC = tex2(MTLPixelFormatR32Float, G.cnx, G.cnz, false, R, S);
        put(tC, W->C.data(), (size_t)G.cnx * 4);
        // Bake the board's actual contact materials once. The last channel follows
        // the piste centreline, so groomer ribs stay continuous around its bends.
        std::vector<__fp16> cn((size_t)G.cnx * G.cnz * 4), pack(cn.size());
        par(G.cnz, [&, this](int j) {
            for (int i = 0; i < W->G.cnx; i++) {
                const Geo& g = W->G;
                float x = g.cx0 + i * g.ccell, z = g.cz0 + j * g.ccell, gx, gz;
                W->grad(x, z, .25f, gx, gz);
                size_t k = (size_t)j * g.cnx + i;
                float dx = x - W->xc(z);
                float rock = ss(1.0f, 1.5f, std::sqrt(gx * gx + gz * gz)) * ss(2, 8, std::fabs(dx) - W->hw(z));
                F4 snow = haldenSnow(x, z, dx);
                pack[k * 4] = snow.x;
                pack[k * 4 + 1] = snow.y;
                pack[k * 4 + 2] = snow.z;
                pack[k * 4 + 3] = dx;
                cn[k * 4] = gx;
                cn[k * 4 + 1] = gz;
                cn[k * 4 + 2] = mx(.35f, W->AO[k]);
                cn[k * 4 + 3] = W->DYE[k] - rock;
            }
        });
        tCN = tex2(MTLPixelFormatRGBA16Float, G.cnx, G.cnz, true, R, S);
        put(tCN, cn.data(), (size_t)G.cnx * 8);
        tPack = tex2(MTLPixelFormatRGBA16Float, G.cnx, G.cnz, true, R, S);
        put(tPack, pack.data(), (size_t)G.cnx * 8);
        tTL = tex2(MTLPixelFormatRGBA16Float, TN, TN, true, R, S);
        put(tTL, tile.data(), (size_t)TN * 8);
        tFb = tex2(MTLPixelFormatRGBA16Float, FN2, FN2, true, R, S);
        put(tFb, fbm.data(), (size_t)FN2 * 8);
        tBG = tex2(MTLPixelFormatRGBA8Unorm, bough.w, bough.h, true, R, S);
        for (int l = 0; l < (int)bough.mip.size() && l < (int)tBG.mipmapLevelCount; l++)
            put(tBG, bough.mip[l].data(), (size_t)std::max(1, bough.w >> l) * 4, l);
        {
            std::vector<uint16_t> n(64 * 64 * 64);
            Rng r{99};
            for (auto& v : n)
                v = (uint16_t)(r() * 65535);
            tNT = tex3(MTLPixelFormatR16Unorm, 64, 64, 64, S);
            [tNT replaceRegion:MTLRegionMake3D(0, 0, 0, 64, 64, 64)
                   mipmapLevel:0
                         slice:0
                     withBytes:n.data()
                   bytesPerRow:128
                 bytesPerImage:8192];
        }
        tW = tex2(MTLPixelFormatR32Float, G.wn, G.wn, false, RW);
        tFC = tex2(MTLPixelFormatRG11B10Float, 8192, 4096, true, RW | MTLTextureUsageRenderTarget);
        tTrail = tex2(MTLPixelFormatRGBA16Float, TRAIL_N, TRAIL_N, true, RW | MTLTextureUsageRenderTarget);
        tRS[0] = tex2(MTLPixelFormatR32Float, 512, 512, false, RW);
        tRS[1] = tex2(MTLPixelFormatR32Float, 256, 256, false, RW);
        for (int l = 0; l <= TRAIL_MIPS; l++)
            tTrailLv[l] = [tTrail newTextureViewWithPixelFormat:MTLPixelFormatRGBA16Float
                                                    textureType:MTLTextureType2D
                                                         levels:NSMakeRange((NSUInteger)l, 1)
                                                         slices:NSMakeRange(0, 1)];
        vDens = tex3(MTLPixelFormatR16Float, GX, GY, GZ, MTLStorageModePrivate);
        vLight = tex3(MTLPixelFormatR16Float, GX / 2, GY / 2, GZ / 2, MTLStorageModePrivate);
        vOcc = tex3(MTLPixelFormatR16Float, GX / BRICK, GY / BRICK, GZ / BRICK, MTLStorageModePrivate);
        tSky = tex2(MTLPixelFormatRG8Unorm, 8192, 1024, false, RW);
        tShade = tex2(MTLPixelFormatR8Unorm, 4096, 4096, true, R | MTLTextureUsageRenderTarget);
        {
            MTLTextureDescriptor* d = [MTLTextureDescriptor new];
            d.textureType = MTLTextureType2DArray;
            d.pixelFormat = MTLPixelFormatRGBA8Unorm;
            d.width = IMP_W;
            d.height = IMP_H;
            d.arrayLength = 6 * IMP_AZ;
            d.mipmapLevelCount = 9;
            d.usage = R | MTLTextureUsageRenderTarget;
            d.storageMode = MTLStorageModePrivate;
            tImA = [dev newTextureWithDescriptor:d];
            tImB = [dev newTextureWithDescriptor:d];
            for (int v = 0; v < 6; v++) {
                float w = .5f, h = 1;
                for (auto& q : M[(size_t)(L0 + v)].v) {
                    w = mx(w, std::hypot(q.p[0], q.p[2]));
                    h = mx(h, q.p[1]);
                }
                impDim[v] = {w * 1.02f, -.5f, h + .1f, 0};
            }
        }
        size_t nv = 0, ni = 0;
        for (auto& m : M) {
            mr.push_back({(uint32_t)nv, (uint32_t)ni, (uint32_t)m.i.size()});
            nv += m.v.size();
            ni += m.i.size();
        }
        bMV = buf(nullptr, nv * sizeof(MV));
        bMI = buf(nullptr, ni * 4);
        for (size_t k = 0; k < M.size(); k++) {
            memcpy((MV*)bMV.contents + mr[k].v, M[k].v.data(), M[k].v.size() * sizeof(MV));
            memcpy((uint32_t*)bMI.contents + mr[k].i, M[k].i.data(), M[k].i.size() * 4);
        }
        std::vector<uint16_t> pi;
        for (int z = 0; z < 32; z++)
            for (int x = 0; x < 32; x++) {
                uint16_t a = (uint16_t)(z * 33 + x), b = a + 1, c = a + 33, d = c + 1;
                for (uint16_t v : {a, c, d, a, d, b})
                    pi.push_back(v);
            }
        bPatchI = buf(pi.data(), pi.size() * 2);
        static const int FS[3][2] = {
            {1, 2},
            {1, 4},
            {2, 4}}; // column and row strides over the one vertex sheet. Shading is baked, so only outlines feel them
        for (int k = 0; k < 3; k++) {
            FarLod& L = farLod[k];
            L.cs = FS[k][0];
            L.rs = FS[k][1];
            const int SC = COLS / SECT;
            std::vector<uint32_t> fi;
            L.bands = 0;
            for (int z = 0; z + 1 < ROWS; z += L.rs, L.bands++) {
                int z1 = std::min(ROWS - 1, z + L.rs);
                for (int x = 0; x < SC; x += L.cs) {
                    uint32_t a = (uint32_t)(z * (COLS + 1) + x), b = a + (uint32_t)L.cs,
                             c = (uint32_t)(z1 * (COLS + 1) + x), d = c + (uint32_t)L.cs;
                    for (uint32_t v : {a, c, d, a, d, b})
                        fi.push_back(v);
                }
            }
            L.b = buf(fi.data(), fi.size() * 4);
        }
        bFarV = [dev newBufferWithLength:(size_t)(COLS + 1) * ROWS * 12 options:MTLResourceStorageModePrivate];
        bGrid = [dev newBufferWithLength:(size_t)GX * GY * GZ * 4 options:MTLResourceStorageModePrivate];
        bGrain = [dev newBufferWithLength:MAXGRAIN * 32 options:MTLResourceStorageModePrivate];
        // Tree poses, varieties and dither seeds never change. Bake them in draw order.
        forest.reserve(W->nearT.size() + W->farT.size());
        for (auto* stand : {&W->nearT, &W->farT})
            for (const Tree& t : *stand)
                forest.push_back(tInst(t, 1));
        instCap = (W->nearT.size() + W->farT.size()) * 5 / 4 + W->rocks.size() * 2 + 64;
        for (auto& s : slot) {
            s.patch = buf(nullptr, 640 * sizeof(PatchI));
            s.inst = buf(nullptr, instCap * sizeof(TInst));
            s.prim = buf(nullptr, 128 * sizeof(Prim));
            s.em = buf(nullptr, 400 * sizeof(EmState));
            s.cum = buf(nullptr, 400 * 4);
            s.ui = buf(nullptr, 2048 * sizeof(UIQ));
            if (!s.inst || !s.ui)
                fail("frame buffer allocation failed");
        }
        for (id<MTLTexture> t :
             {tC, tCN, tPack, tTL, tFb, tBG, tNT, tW, tFC, tTrail, tTrailLv[0], tTrailLv[TRAIL_MIPS],
              tRS[0], tRS[1], tSky, tShade, tImA, tImB, vDens, vLight, vOcc})
            if (!t)
                fail("texture allocation failed");
        if (!bMV || !bFarV || !bGrid)
            fail("buffer allocation failed");
        makeBanner();
    }
    void makeBanner() { // the finish cloth, lettered with a system face
        const int w = 1536, h = 144;
        std::vector<uint8_t> px((size_t)w * h, 0);
        CGColorSpaceRef cs = CGColorSpaceCreateDeviceGray();
        CGContextRef c = CGBitmapContextCreate(px.data(), w, h, 8, w, cs, (CGBitmapInfo)kCGImageAlphaNone);
        CGColorSpaceRelease(cs);
        if (c) {
            CTFontRef f = CTFontCreateWithName(CFSTR("Futura-Medium"), 92, nullptr);
            NSDictionary* at = @{
                (id)kCTFontAttributeName : (__bridge id)f,
                (id)kCTForegroundColorFromContextAttributeName : @YES,
                (id)kCTKernAttributeName : @26
            };
            CTLineRef l = CTLineCreateWithAttributedString(
                (__bridge CFAttributedStringRef)[[NSAttributedString alloc] initWithString:@"DOWNHILL" attributes:at]);
            double wd = CTLineGetTypographicBounds(l, nullptr, nullptr, nullptr);
            CGContextSetGrayFillColor(c, 1, 1);
            CGContextSetTextPosition(c, (w - wd + 26) * .5, 40);
            CTLineDraw(l, c);
            CFRelease(l);
            CFRelease(f);
            CGContextFillRect(c, CGRectMake(0, 0, w, 5));
            CGContextFillRect(c, CGRectMake(0, h - 5, w, 5));
            CGContextRelease(c);
        }
        tWM = tex2(MTLPixelFormatR8Unorm, w, h, false, MTLTextureUsageShaderRead, MTLStorageModeShared);
        put(tWM, px.data(), w);
    }
    void setupSun() {
        auto dir = [](float el, float az) {
            el *= PI / 180;
            az *= PI / 180;
            return v3(std::sin(az) * std::cos(el), std::sin(el), std::cos(az) * std::cos(el));
        };
        sun = dir(11.8f, -31.5f);
        sunF = dir(22.f, -98.f);
        V3 r0 = norm(cross(UP, sun)), w0 = cross(sun, r0), s = v3(0, W->H(0, 1440) - W->H(0, 0), 1440),
           A = norm(r0 * dot(s, r0) + w0 * dot(s, w0)), B = cross(sun, A);
        float lo = 1e9f, hi = -1e9f;
        for (float z = -60; z <= 1560; z += 20)
            for (float dx = -75; dx <= 75; dx += 75) {
                float x = W->xc(z) + dx, a = dot(v3(x, W->H(x, z), z), A);
                lo = mn(lo, a);
                hi = mx(hi, a);
            }
        const float ext = 160;
        int n = std::min(MAXTILE, (int)std::ceil((hi - lo) / 152));
        float stride = mx(152.f, (hi - lo) / n);
        base.sun = f4(sun, 0);
        base.sunF = f4(sunF, 0);
        base.shA = f4(A, lo);
        base.shB = f4(B, (float)n);
        base.shP = {stride, mx(ext, stride + 6), 700, ext / 4096};
        for (int k = 0; k < n; k++) {
            float ak = lo + (k + .5f) * stride, bz = 0, be = 1e9f;
            for (float z = -80; z < 1600; z += 1) {
                float d = std::fabs(dot(v3(W->xc(z), W->H(W->xc(z), z), z), A) - ak);
                if (d < be) {
                    be = d;
                    bz = z;
                }
            }
            V3 p = v3(W->xc(bz), W->H(W->xc(bz), bz) + 5, bz);
            base.tile[k] = {ak, dot(p, B), dot(p, sun), bz};
        }
    }
    // cloud over the dome, a portrait of every tree on eight bearings, and the shade of the outer forest
    void bakeScenery(NSMutableArray<id<MTLCommandBuffer>>* cbs) {
        id<MTLCommandBuffer> cb = [queue commandBuffer];
        id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
        [e setTexture:tSky atIndex:0];
        d2(e, kSky, tSky.width, tSky.height);
        [e endEncoding];
        id<MTLTexture> z = tex2(F_DEP, IMP_W, IMP_H, false, MTLTextureUsageRenderTarget);
        if (!z) {
            fail("portrait depth allocation failed");
            return;
        }
        for (int v = 0; v < 6; v++)
            for (int k = 0; k < IMP_AZ; k++) {
                MTLRenderPassDescriptor* rp = [MTLRenderPassDescriptor new];
                int c = 0;
                for (id<MTLTexture> t : {tImA, tImB}) {
                    auto a = rp.colorAttachments[(NSUInteger)c++];
                    a.texture = t;
                    a.slice = (NSUInteger)(v * IMP_AZ + k);
                    a.loadAction = MTLLoadActionClear;
                    a.clearColor = MTLClearColorMake(0, 0, 0, 0);
                    a.storeAction = MTLStoreActionStore;
                }
                rp.depthAttachment.texture = z;
                rp.depthAttachment.loadAction = MTLLoadActionClear;
                rp.depthAttachment.clearDepth = 0;
                rp.depthAttachment.storeAction = MTLStoreActionDontCare;
                float an = 2 * PI * k / IMP_AZ;
                F4 A = {std::cos(an), std::sin(an), 0, 0};
                const MR& q = mr[(size_t)(L0 + v)];
                id<MTLRenderCommandEncoder> r = [cb renderCommandEncoderWithDescriptor:rp];
                [r setRenderPipelineState:pImpB];
                [r setDepthStencilState:dWrite];
                [r setCullMode:MTLCullModeNone];
                [r setVertexBuffer:bMV offset:0 atIndex:1];
                [r setVertexBytes:&A length:sizeof A atIndex:2];
                [r setVertexBytes:&impDim[v] length:sizeof(F4) atIndex:3];
                [r setFragmentBytes:&A length:sizeof A atIndex:2];
                [r setFragmentTexture:tBG atIndex:0];
                [r setFragmentTexture:tNT atIndex:1];
                [r drawIndexedPrimitives:MTLPrimitiveTypeTriangle
                              indexCount:q.n
                               indexType:MTLIndexTypeUInt32
                             indexBuffer:bMI
                       indexBufferOffset:q.i * 4
                           instanceCount:1
                              baseVertex:q.v
                            baseInstance:0];
                [r endEncoding];
            }
        const World* w = W;
        const std::vector<Tree>& ft = w->farT;
        std::vector<F4> sh(ft.size() + 1, F4{-9999, -9999, 1, 1});
        F4* sp = sh.data();
        const float hh = std::hypot(sun.x, sun.z), hx = -sun.x / hh, hz = -sun.z / hh, te = sun.y / hh;
        const int NJ = 64;
        par(NJ, [=, &ft](int j) {
            for (size_t i = ft.size() * (size_t)j / NJ; i < ft.size() * (size_t)(j + 1) / NJ;
                 i++) { // length follows the slope the shade falls on
                const Tree& t = ft[i];
                const float *T0 = w->T.data(), *M0 = w->MAP.data(),
                            sl = (groundW(t.x + hx * 12, t.z + hz * 12, 9, T0, M0, w->G) -
                                  groundW(t.x, t.z, 9, T0, M0, w->G)) /
                                 12;
                sp[i] = {t.x, t.z, mx(3, mn(60, t.H / mx(.16f, te + sl))), TREE_W[t.var] * t.s};
            }
        });
        id<MTLBuffer> bs = buf(sh.data(), sh.size() * sizeof(F4));
        MTLRenderPassDescriptor* rp = [MTLRenderPassDescriptor new];
        rp.colorAttachments[0].texture = tShade;
        rp.colorAttachments[0].loadAction = MTLLoadActionClear;
        rp.colorAttachments[0].clearColor = MTLClearColorMake(1, 1, 1, 1);
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        F4 A = {hx, hz, 0, 0};
        id<MTLRenderCommandEncoder> r = [cb renderCommandEncoderWithDescriptor:rp];
        [r setRenderPipelineState:pShade];
        [r setVertexBuffer:bs offset:0 atIndex:0];
        [r setVertexBytes:&A length:sizeof A atIndex:1];
        [r drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4 instanceCount:sh.size()];
        [r endEncoding];
        id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder];
        [b generateMipmapsForTexture:tImA];
        [b generateMipmapsForTexture:tImB];
        [b generateMipmapsForTexture:tShade];
        [b endEncoding];
        [cb commit];
        [cbs addObject:cb];
    }
    void bake() {
        Geo G = W->G;
        id<MTLBuffer> bT = buf(W->T.data(), W->T.size() * 4), bM = buf(W->MAP.data(), W->MAP.size() * 4);
        size_t N = (size_t)G.fn * G.fn;
        std::vector<uint16_t> hm(N);
        const float* mp = W->MAP.data();
        uint16_t* hp = hm.data();
        par(G.fn, [=](int j) {
            for (int i = 0; i < G.fn; i++) {
                size_t k = (size_t)j * G.fn + i;
                hp[k] = (uint16_t)(sat((mp[k] + 1100) / 4000) * 65535);
            }
        });
        id<MTLTexture> tH =
            tex2(MTLPixelFormatR16Unorm, G.fn, G.fn, false, MTLTextureUsageShaderRead, MTLStorageModeShared);
        put(tH, hm.data(), (size_t)G.fn * 2);
        NSMutableArray<id<MTLCommandBuffer>>* cbs = [NSMutableArray array];
        {
            id<MTLCommandBuffer> cb = [queue commandBuffer];
            id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder];
            [b generateMipmapsForTexture:tCN];
            [b generateMipmapsForTexture:tPack];
            [b generateMipmapsForTexture:tTL];
            [b generateMipmapsForTexture:tFb];
            [b endEncoding];
            id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
            [e setBytes:&G length:sizeof G atIndex:0];
            [e setBuffer:bT offset:0 atIndex:1];
            [e setBuffer:bM offset:0 atIndex:2];
            [e setTexture:tW atIndex:0];
            d2(e, kWide, G.wn, G.wn);
            [e setBuffer:bFarV offset:0 atIndex:3];
            d2(e, kFarV, COLS + 1, ROWS);
            [e endEncoding];
            [cb commit];
            [cbs addObject:cb];
        }
        bakeScenery(cbs);
        PostU U;
        U.a = f4(sun, 0);
        U.b = f4(sunF, 0);
        const uint FW = 8192, FH = 4096, step = 256;
        for (uint y = 0; y < FH; y += step) { // in slices, so no single submission holds the display
            id<MTLCommandBuffer> cb = [queue commandBuffer];
            id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
            uint R[4] = {y, FW, FH, 0};
            [e setBytes:&G length:sizeof G atIndex:0];
            [e setBuffer:bT offset:0 atIndex:1];
            [e setBuffer:bM offset:0 atIndex:2];
            [e setBytes:&U length:sizeof U atIndex:3];
            [e setBytes:R length:16 atIndex:4];
            [e setTexture:tH atIndex:0];
            [e setTexture:tFC atIndex:1];
            [e setTexture:tNT atIndex:2];
            d2(e, kFarB, FW, step);
            [e endEncoding];
            if (y + step >= FH) {
                id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder];
                [b generateMipmapsForTexture:tFC];
                [b endEncoding];
            }
            [cb commit];
            [cbs addObject:cb];
        }
        int n = (int)base.shB.w;
        MTLTextureDescriptor* d = [MTLTextureDescriptor new];
        d.textureType = MTLTextureType2DArray;
        d.pixelFormat = MTLPixelFormatDepth16Unorm;
        d.width = d.height = 4096;
        d.arrayLength = (NSUInteger)n;
        d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        d.storageMode = MTLStorageModePrivate;
        tSM = [dev newTextureWithDescriptor:d];
        if (!tSM) {
            fail("sun map allocation failed");
            return;
        }
        V3 A = {base.shA.x, base.shA.y, base.shA.z}, B = {base.shB.x, base.shB.y, base.shB.z};
        float half = base.shP.y * .5f + 16;
        for (int k = 0; k < n; k++) {
            std::vector<TInst> in[NMESH];
            F4 tl = base.tile[k];
            auto add = [&](const Tree& t, int m) {
                V3 p = {t.x, t.y, t.z};
                if (std::fabs(dot(p, A) - tl.x) < half && std::fabs(dot(p, B) - tl.y) < half)
                    in[m].push_back(tInst(t, 1));
            };
            for (auto& t : W->nearT)
                add(t, (std::fabs(t.x - W->xc(t.z)) < 27 ? L0 : L1) + t.var);
            for (auto& t : W->farT)
                if (t.z < 1600 && std::fabs(t.x - W->xc(t.z)) < 100)
                    add(t, L1 + t.var);
            for (auto& t : W->rocks)
                add(t, R0 + t.var);
            std::vector<TInst> all;
            size_t off[NMESH];
            for (int m = 0; m < NMESH; m++) {
                off[m] = all.size();
                all.insert(all.end(), in[m].begin(), in[m].end());
            }
            if (all.empty())
                all.push_back(TInst());
            id<MTLBuffer> bi = buf(all.data(), all.size() * sizeof(TInst));
            MTLRenderPassDescriptor* rp = [MTLRenderPassDescriptor new];
            rp.depthAttachment.texture = tSM;
            rp.depthAttachment.slice = (NSUInteger)k;
            rp.depthAttachment.loadAction = MTLLoadActionClear;
            rp.depthAttachment.clearDepth = 1;
            rp.depthAttachment.storeAction = MTLStoreActionStore;
            id<MTLCommandBuffer> cb = [queue commandBuffer];
            id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:rp];
            [e setDepthStencilState:dShadow];
            [e setDepthClipMode:MTLDepthClipModeClamp];
            [e setCullMode:MTLCullModeNone];
            [e setDepthBias:3 slopeScale:1.5f clamp:.01f];
            [e setVertexBytes:&base length:sizeof base atIndex:0];
            [e setVertexBytes:&G length:sizeof G atIndex:1];
            [e setVertexBytes:&tl length:sizeof tl atIndex:3];
            [e setVertexTexture:tC atIndex:0];
            [e setVertexTexture:tW atIndex:1];
            [e setRenderPipelineState:pTerSh];
            [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:310 * 340 * 6];
            [e setRenderPipelineState:pTreeSh];
            [e setVertexBuffer:bMV offset:0 atIndex:1];
            [e setFragmentTexture:tBG atIndex:0];
            for (int m = 0; m < NMESH; m++)
                if (!in[m].empty()) {
                    [e setVertexBuffer:bi offset:off[m] * sizeof(TInst) atIndex:2];
                    [e drawIndexedPrimitives:MTLPrimitiveTypeTriangle
                                  indexCount:mr[m].n
                                   indexType:MTLIndexTypeUInt32
                                 indexBuffer:bMI
                           indexBufferOffset:mr[m].i * 4
                               instanceCount:in[m].size()
                                  baseVertex:mr[m].v
                                baseInstance:0];
                }
            [e endEncoding];
            [cb commit];
            [cbs addObject:cb];
        }
        for (id<MTLCommandBuffer> cb in cbs) {
            [cb waitUntilCompleted];
            if (cb.status == MTLCommandBufferStatusError) {
                fail("launch bake", cb.error);
                return;
            }
        }
        W->MAP.clear();
        W->MAP.shrink_to_fit();
    }

    // ------------------------------------------------ per frame
    bool resize(int w, int h) {
        w = std::max(320, w & ~1);
        h = std::max(180, h & ~1);
        const int sm = 4;
        if (T.W == w && T.H == h && T.S == sm)
            return true;
        // Reuse the largest map seen so far across detail changes. In-flight buffers stay alive
        // through the command buffer even if a window resize replaces them here.
        size_t bytes = (riderTiles(512, 512) + riderTiles(w, h)) * sizeof(RiderTile);
        for (auto& s : slot) {
            if (!s.tiles || s.tiles.length < bytes)
                s.tiles = buf(nullptr, bytes);
            if (!s.tiles)
                return false;
        }
        for (auto& p : pool)
            if (p.W == w && p.H == h && p.S == sm) {
                T = p;
                return true;
            } // a tier seen before costs nothing to return to
        T = Targets();
        const MTLTextureUsage R = MTLTextureUsageShaderRead, A = MTLTextureUsageRenderTarget,
                              C = MTLTextureUsageShaderWrite;
        auto ms = [&](MTLPixelFormat f) {
            MTLTextureDescriptor* d = [MTLTextureDescriptor new];
            d.textureType = MTLTextureType2DMultisample;
            d.sampleCount = (NSUInteger)sm;
            d.pixelFormat = f;
            d.width = (NSUInteger)w;
            d.height = (NSUInteger)h;
            d.usage = A;
            d.storageMode = MTLStorageModeMemoryless;
            return [dev newTextureWithDescriptor:d];
        };
        T.msC = ms(F_HDR);
        T.msD = ms(F_DEP);
        T.hdr = tex2(F_HDR, w, h, false, A | R);
        T.dep = tex2(F_DEP, w, h, false, A | R);
        T.pow = tex2(F_HDR, w / 2, h / 2, false, R | C);
        int a = (w + 3) / 4, b = (h + 3) / 4, c = (a + 3) / 4, d = (b + 3) / 4;
        T.b0 = tex2(F_HDR, a, b, false, R | C);
        T.b1 = tex2(F_HDR, a, b, false, R | C);
        T.c0 = tex2(F_HDR, c, d, false, R | C);
        T.c1 = tex2(F_HDR, c, d, false, R | C);
        T.ldr = tex2(F_OUT, w, h, false, A | R);
        for (id<MTLTexture> t : {T.msC, T.msD, T.hdr, T.dep, T.pow, T.b0, T.b1, T.c0, T.c1, T.ldr})
            if (!t) {
                T = Targets();
                return false;
            }
        T.W = w;
        T.H = h;
        T.S = sm;
        if ((int)pool.size() >= NTIER)
            pool.erase(pool.begin());
        pool.push_back(T);
        return true;
    }
    void setTier(int i) { ql = TIERS[std::max(0, std::min(NTIER - 1, i))]; }
    void windowChanged() {
        pool.clear();
    } // sizes kept for the old window are no use; frames in flight hold their own references
    static void budget(int dw, int dh, float scale, int& w, int& h) {
        double px = 1600.0 * 900 * scale * scale, s = std::min(1.0, std::sqrt(px / std::max(1.0, (double)dw * dh)));
        w = (int)std::lround(dw * s);
        h = (int)std::lround(dh * s);
    }
    void sunlit(V3 p, bool snap) { // is the snow round the rider in sun? tints the bounce light
        float v = 1;
        int b = (int)((p.z + 60) / 8);
        for (int k = std::max(0, b); k <= std::min((int)W->bins.size() - 1, b + 8); k++)
            for (int i : W->bins[k]) {
                const Obst& o = W->obst[i];
                if (o.kind)
                    continue;
                float dx = o.x - p.x, dz = o.z - p.z, hh = std::hypot(sun.x, sun.z),
                      t = (dx * sun.x + dz * sun.z) / (hh * hh);
                if (t <= 0)
                    continue;
                float l = std::fabs(dx * sun.z - dz * sun.x) / hh, y = p.y + 1 + t * sun.y - o.y, u = y / o.h;
                if (u < 0 || u > 1)
                    continue;
                v = mn(v, ss(.45f, 1.5f, l / (1.9f * (1 - u) * o.h / 13 + .05f)));
            }
        lit = snap ? v : lit + (v - lit) * .16f;
    }
    // Limit the expensive per-ray sphere tests to parts of the rider that can reach this tile.
    // Allocate the camera map and orthographic shadow map together, once per in-flight slot.
    static size_t riderTiles(int w, int h) {
        return size_t((w + RIDER_TILE - 1) / RIDER_TILE) * ((h + RIDER_TILE - 1) / RIDER_TILE);
    }
    static void binRider(RiderTile* tiles, int w, int h, const Rig& rig, int n, V3 origin, V3 right, V3 up, V3 forward,
                         float halfWidth, bool sunMap) {
        const int pitch = (w + RIDER_TILE - 1) / RIDER_TILE;
        const float scale = .5f * w / halfWidth;
        memset(tiles, 0, riderTiles(w, h) * sizeof(*tiles));
        for (int i = 0; i < n; ++i) {
            const Prim& b = rig.P[i];
            V3 c = {b.o.x, b.o.y, b.o.z};
            if (b.m.x < .5f || b.m.x > 3.5f)
                c = c + v3(b.Y.x, b.Y.y, b.Y.z) * (.5f * b.o.w);
            c = c - origin;
            // Include both gather pads, plus a little slack for float error far down the run.
            float r = b.e.w + b.m.z + .032f;
            float x = dot(c, right), y = dot(c, up) * (sunMap ? 1.f : -1.f);
            float z = sunMap ? 1.f : dot(c, forward), dz = sunMap ? 0.f : r;
            int x0 = 0, y0 = 0, x1 = w - 1, y1 = h - 1;
            if (z > dz + .001f) {
                // Project the enclosing box. A sphere crossing the eye plane takes the full map.
                auto project = [&](float a, float sign, int dim) {
                    float q = a + sign * r;
                    float pixel = .5f * dim + scale * q / (z - (q * sign > 0 ? dz : -dz));
                    return int(mx(0, mn(dim - 1, pixel + sign * 2)));
                };
                x0 = project(x, -1, w);
                x1 = project(x, 1, w);
                y0 = project(y, -1, h);
                y1 = project(y, 1, h);
            }
            for (int v = y0 / RIDER_TILE; v <= y1 / RIDER_TILE; v++)
                for (int u = x0 / RIDER_TILE; u <= x1 / RIDER_TILE; u++)
                    tiles[v * pitch + u].bits[i / 32] |= 1u << (i % 32);
        }
    }

    // s.stamps is consumed. target may be a drawable or an offscreen texture.
    void frame(id<MTLCommandBuffer> cb, id<MTLTexture> target, Sim& s, const Body& b, const Cam& cam, double simT,
               double wall, float fade, const UIBatch& ui) {
        Slot& S = slot[ring];
        ring = (ring + 1) % RINGN;
        frameNo++;
        const Pipes& PL = pipe[ql.lite];
        id<MTLTexture> RSM = tRS[ql.rs];
        const Geo G = W->G;
        FrameU F = base;
        float asp = (float)T.H / T.W;
        V3 cp = cam.p;
        float dtc = (float)mx(1e-3f, (float)(wall - lastT));
        V3 cv = (cp - lastCam) * (1 / dtc);
        if (dtc > .25f || len(cv) > 60)
            cv = v3(0, 0, 0);
        lastCam = cp;
        lastT = wall;
        F.camP = f4(cp, (float)std::fmod(wall, 4096));
        F.camR = f4(cam.r, cam.tanH);
        F.camU = f4(cam.u, cam.tanH * asp);
        F.camF = f4(cam.f, 2 * cam.tanH / T.W);
        F.W = T.W;
        F.Hh = T.H;
        F.frame = frameNo;
        F.cvel = f4(cv, 1.f / 110);
        sunlit(b.p, s.trailReset);
        F.rider = f4(b.p, lit);
        Rig rig;
        buildRider(b, (float)std::fmod(wall, 4096), rig);
        F.nPrim = (int)std::min<size_t>(rig.P.size(), 32 * RIDER_WORDS);
        memcpy(S.prim.contents, rig.P.data(), (size_t)F.nPrim * sizeof(Prim));
        V3 lo, hi;
        rig.bounds(lo, hi);
        F.bb0 = f4(lo, 0);
        F.bb1 = f4(hi, 0);
        V3 rr = norm(cross(UP, sun)), ru = cross(sun, rr), rc = (lo + hi) * .5f;
        F.rsO = f4(rc, 1.55f);
        F.rsR = f4(rr, 0);
        F.rsU = f4(ru, 0);
        int rs = (int)RSM.width;
        size_t sunTiles = riderTiles(rs, rs);
        auto* tiles = static_cast<RiderTile*>(S.tiles.contents);
        binRider(tiles, rs, rs, rig, F.nPrim, rc, rr, ru, sun, F.rsO.w, true);
        binRider(tiles + sunTiles, T.W, T.H, rig, F.nPrim, cp, cam.r, cam.u, cam.f, cam.tanH, false);
        // powder window
        const int maxN = (int)((EM_LIFE + .08f) * EM_RATE);
        int n = std::min<int>(maxN, (int)s.em.size());
        PartU pu;
        memset(&pu, 0, sizeof pu);
        PartU pg = pu;
        bool pow = false;
        if (n > 2) {
            size_t o = s.em.size() - n;
            memcpy(S.em.contents, &s.em[o], n * sizeof(EmState));
            uint* c = (uint*)S.cum.contents;
            for (int i = 0; i < n; i++)
                c[i] = (uint)s.cum[o + i];
            float t1 = (float)std::fmod(s.emT, 4096), t0 = t1 - (n - 1) / EM_RATE;
            pu.t0 = t0;
            pu.time = t1 - (float)(s.time - simT);
            pu.n = n;
            pu.first = c[0];
            pu.count = c[n - 1] - c[0];
            if (pu.count > MAXSPLAT) {
                pu.first += pu.count - MAXSPLAT;
                pu.count = MAXSPLAT;
            }
            pu.scale = .185f;
            pu.cam = f4(cp, 0);
            pu.pxAngle = F.camF.w;
            int j = std::max(0, n - 1 - (int)(GRAIN_LIFE * EM_RATE));
            pg = pu;
            uint a = (uint)std::ceil(c[j] / GRAIN_RATIO), e = (uint)(c[n - 1] / GRAIN_RATIO);
            pg.first = a;
            pg.count = e > a ? e - a : 0;
            if (pg.count > MAXGRAIN) {
                pg.first += pg.count - MAXGRAIN;
                pg.count = MAXGRAIN;
            }
            // thinner tiers keep every nth particle by its own number, so the ones that stay never flicker, and each splat carries more snow
            auto thin = [](PartU& u, int st) {
                uint k = (uint)st, end = u.first + u.count, f = (u.first + k - 1) / k * k;
                u.count = end > f ? (end - f + k - 1) / k : 0;
                u.first = f;
                u.stride = (float)st;
            };
            thin(pu, ql.splat);
            thin(pg, ql.grain);
            pu.scale *= (float)ql.splat;
            pow = pu.count > 0;
        }
        float gy = W->H(b.p.x, b.p.z);
        // The wake belongs to the board even when the lens cuts to the other
        // side of the piste. Bias the lattice towards the last third-second of track.
        float wakeX = b.p.x;
        if (n)
            wakeX += std::clamp((s.em[s.em.size() - std::min(n, 1 + int(.34f * EM_RATE))].p.x - b.p.x) * .4f,
                                -1.5f, 1.5f);
        F.grid = {std::floor(wakeX / GH - GX * .5f), std::floor((gy + GSHEAR * b.p.z - 1.5f) / GH),
                  std::floor((b.p.z - 10.f) / GH), float(pg.first & 65535u)};
        pu.grid = F.grid;
        pg.grid = F.grid;
        F.misc = {(float)s.nextGate, s.gateGlow, sat(b.speed / 26), pow ? 1.f : 0.f};

        // terrain patches round the rider
        const float c0 = .07f;
        const int LV = 8;
        PatchI* PI2 = (PatchI*)S.patch.contents;
        int np = 0;
        // Project all four corners into the horizontal plane. Pitch and roll
        // widen the footprint at the bottom of a downhill or crane shot.
        float fl = mx(std::hypot(cam.f.x, cam.f.z), 1e-5f), fx = cam.f.x / fl, fz = cam.f.z / fl;
        float th = 0, vx = b.p.x, vz = b.p.z;
        bool overhead = false;
        for (float i : {-1.f, 1.f})
            for (float j : {-1.f, 1.f}) {
                V3 corner = cam.f + cam.r * (i * cam.tanH) + cam.u * (j * cam.tanH * asp);
                float front = corner.x * fx + corner.z * fz;
                if (front <= .01f)
                    overhead = true;
                else
                    th = mx(th, std::fabs(corner.x * fz - corner.z * fx) / front);
            }
        float edgeRadius = std::sqrt(1 + th * th);
        auto vis = [&](float x, float z, float r) {
            float dx = x - cp.x, dz = z - cp.z, f = dx * fx + dz * fz, l = std::fabs(dx * fz - dz * fx);
            return overhead || (f > -r && l < mx(f, 0) * th + r * edgeRadius);
        };
        auto org = [&](int l, float v) {
            float sp = 32 * c0 * (1 << l);
            return (std::floor((v - 4 * sp) / (2 * sp) + .5f)) * 2 * sp;
        };
        for (int l = ql.first; l < LV; l++) {
            const bool hole = l > ql.first;
            float c = c0 * (1 << l), sp = 32 * c, ox = org(l, vx), oz = org(l, vz), ix = 0, iz = 0;
            if (hole) {
                ix = org(l - 1, vx);
                iz = org(l - 1, vz);
            }
            for (int j = 0; j < 8; j++)
                for (int i = 0; i < 8; i++) {
                    float x = ox + i * sp, z = oz + j * sp, mxx = x + sp * .5f, mz = z + sp * .5f;
                    if (hole && mxx > ix && mxx < ix + 4 * sp && mz > iz && mz < iz + 4 * sp)
                        continue;
                    if (!vis(mxx, mz, sp * .75f))
                        continue;
                    if (np < 640)
                        PI2[np++] = {x, z, c, ox, oz, 8 * sp, 0, 0};
                }
            if (l == LV - 1)
                F.clip = {ox, oz, 8 * sp, 0};
        }

        // timber: distance picks the model, a dithered band hides the change
        for (auto& v : bucket)
            v.clear();
        const float D[2] = {17 * ql.lod, 42 * ql.lod}, tH = cam.tanH, tV = cam.tanH * asp, kH = std::sqrt(1 + tH * tH),
                    kV = std::sqrt(1 + tV * tV), tiny = F.camF.w * 1.6f;
        auto seen = [&](V3 c, float rad) {
            V3 q = c - cp;
            float f = dot(q, cam.f), g = mx(f, 0);
            return f > -rad && std::fabs(dot(q, cam.r)) < g * tH + rad * kH &&
                   std::fabs(dot(q, cam.u)) < g * tV + rad * kV;
        }; // the true view cone, roll and all
        for (const TInst& t : forest) {
            float dx = t.p.x - cp.x, dz = t.p.z - cp.z;
            if (!seen(v3(t.p.x, t.p.y + t.m.z * .5f, t.p.z), t.m.z * .5f + 2.2f))
                continue;
            float d = std::sqrt(dx * dx + dz * dz);
            if (t.m.z < d * tiny)
                continue;
            int l = d < D[0] ? 0 : d < D[1] ? 1 : 2;
            const int var = int(t.m.w);
            auto pick = [&](int q) { return q == 0 ? L0 + var : q == 1 ? L1 + var : (int)IMP; };
            if (l < 2 && d > D[l] * .88f) {
                float k = mx(.004f, mn(.996f, (D[l] - d) / (D[l] * .12f)));
                TInst crossfade = t;
                crossfade.m.y = k;
                bucket[pick(l)].push_back(crossfade);
                crossfade.m.y = -k;
                bucket[pick(l + 1)].push_back(crossfade);
            } else
                bucket[pick(l)].push_back(t);
        }
        for (auto& t : W->rocks) {
            float d = std::hypot(t.x - cp.x, t.z - cp.z);
            if (d < 420 && seen(v3(t.x, t.y, t.z), 1.6f * t.s + .4f))
                bucket[(d < 34 * ql.lod ? R0 : R1) + t.var].push_back(tInst(t, 1));
        }
        bucket[PROPS].push_back({{0, 0, 0, 1}, {1, 0, 0, 0}, {.5f, 1, 0, -1}});
        size_t at = 0, off[NBUCKET];
        TInst* TI = (TInst*)S.inst.contents;
        lastTris = np * 2048;
        for (int m = 0; m < NBUCKET; m++) {
            size_t k = std::min(bucket[m].size(), instCap - at);
            bucket[m].resize(k);
            off[m] = at;
            if (k)
                memcpy(TI + at, bucket[m].data(), k * sizeof(TInst));
            at += k;
            lastTris += (int)(m == IMP ? k * 2 : k * mr[m].n / 3);
        }

        // ---- simulation of snow on the GPU
        // as few encoders as will do: on a GPU shared with other work, every boundary is another wait in the queue
        struct Rect {
            int x, z, w, h;
        };
        std::vector<Rect> dirty;
        id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
        if (pow) {
            [e setBuffer:bGrid offset:0 atIndex:0];
            d1(e, kGClr, (NSUInteger)GX * GY * GZ / 4);
        }
        {
            int ox = (int)std::floor(b.p.x / TRAIL_C) - TRAIL_N / 2,
                oz = (int)std::floor(b.p.z / TRAIL_C) - TRAIL_N / 2;
            [e setTexture:tTrail atIndex:0];
            auto clear = [&](int x, int z, int w, int h) {
                if (w <= 0 || h <= 0)
                    return;
                TrailU u = {x, z, 0, 0};
                [e setBytes:&u length:sizeof u atIndex:0];
                d2(e, kClear, (NSUInteger)w, (NSUInteger)h);
                dirty.push_back({x, z, w, h});
            };
            int dx = ox - tox, dz = oz - toz;
            if (!trailInit || s.trailReset || std::abs(dx) >= TRAIL_N || std::abs(dz) >= TRAIL_N)
                clear(ox, oz, TRAIL_N, TRAIL_N);
            else {
                if (dx > 0)
                    clear(tox + TRAIL_N, oz, dx, TRAIL_N);
                else
                    clear(ox, oz, -dx, TRAIL_N);
                if (dz > 0)
                    clear(ox, toz + TRAIL_N, TRAIL_N, dz);
                else
                    clear(ox, oz, TRAIL_N, -dz);
            }
            // A replay can pre-roll the entire visible trail on its first frame.
            trailInit = true;
            s.trailReset = false;
            tox = ox;
            toz = oz;
            for (size_t i = 0; i < s.stamps.size(); i += 32) {
                int k = (int)std::min<size_t>(32, s.stamps.size() - i);
                float x0 = 1e9f, x1 = -1e9f, z0 = 1e9f, z1 = -1e9f;
                for (int j = 0; j < k; j++) {
                    F4 a = s.stamps[i + j].a;
                    x0 = mn(x0, mn(a.x, a.z));
                    x1 = mx(x1, mx(a.x, a.z));
                    z0 = mn(z0, mn(a.y, a.w));
                    z1 = mx(z1, mx(a.y, a.w));
                }
                int ax = std::max(ox, (int)std::floor((x0 - 2.1f) / TRAIL_C)),
                    bx = std::min(ox + TRAIL_N, (int)std::ceil((x1 + 2.1f) / TRAIL_C)),
                    az = std::max(oz, (int)std::floor((z0 - 2.1f) / TRAIL_C)),
                    bz = std::min(oz + TRAIL_N, (int)std::ceil((z1 + 2.1f) / TRAIL_C));
                if (bx <= ax || bz <= az)
                    continue;
                TrailU u = {ax, az, k, 0};
                [e setBytes:&u length:sizeof u atIndex:0];
                [e setBytes:&s.stamps[i] length:(size_t)k * sizeof(StampU) atIndex:1];
                d2(e, kStamp, (NSUInteger)(bx - ax), (NSUInteger)(bz - az));
                dirty.push_back({ax, az, bx - ax, bz - az});
            }
            for (int l = 1; l <= TRAIL_MIPS && !dirty.empty();
                 l++) { // refresh the mips under what changed, not all four million texels
                [e setTexture:tTrailLv[l - 1] atIndex:0];
                [e setTexture:tTrailLv[l] atIndex:1];
                for (auto& q : dirty) {
                    int x0 = q.x >> l, z0 = q.z >> l, x1 = (q.x + q.w - 1) >> l, z1 = (q.z + q.h - 1) >> l;
                    TrailU u = {x0, z0, 0, 0};
                    [e setBytes:&u length:sizeof u atIndex:0];
                    d2(e, kMip, (NSUInteger)(x1 - x0 + 1), (NSUInteger)(z1 - z0 + 1));
                }
            }
            s.stamps.clear();
            F.trail = {b.p.x, b.p.z, TRAIL_N * TRAIL_C * .47f, pg.stride};
        }
        [e setBytes:&F length:sizeof F atIndex:0];
        [e setBuffer:S.prim offset:0 atIndex:1];
        [e setBuffer:S.tiles offset:0 atIndex:2];
        [e setTexture:RSM atIndex:0];
        [e setTexture:tNT atIndex:1];
        d2(e, kRidSh, RSM.width, RSM.height);
        if (pow) {
            [e setBytes:&pu length:sizeof pu atIndex:0];
            [e setBuffer:S.cum offset:0 atIndex:1];
            [e setBuffer:S.em offset:0 atIndex:2];
            [e setBuffer:bGrid offset:0 atIndex:3];
            [e setTexture:tNT atIndex:0];
            d1(e, kSplat, pu.count);
            [e setBuffer:bGrid offset:0 atIndex:0];
            [e setBytes:&pu length:sizeof pu atIndex:1];
            [e setTexture:vDens atIndex:0];
            d3(e, kRes, GX, GY, GZ);
            [e setTexture:vOcc atIndex:1];
            // One SIMD group shares the 10x10x10 density reads for each brick.
            [e setComputePipelineState:kOcc];
            [e dispatchThreadgroups:MTLSizeMake(GX / BRICK, GY / BRICK, GZ / BRICK)
                threadsPerThreadgroup:MTLSizeMake(kOcc.threadExecutionWidth, 1, 1)];
            [e setBytes:&F length:sizeof F atIndex:0];
            [e setTexture:vLight atIndex:1];
            d3(e, PL.light, GX / 2, GY / 2, GZ / 2);
            if (pg.count) {
                [e setBytes:&pg length:sizeof pg atIndex:0];
                [e setBuffer:S.cum offset:0 atIndex:1];
                [e setBuffer:S.em offset:0 atIndex:2];
                [e setBuffer:bGrain offset:0 atIndex:3];
                [e setTexture:tNT atIndex:0];
                d1(e, kGrains, pg.count);
            }
        }
        [e endEncoding];

        // ---- the picture
        MTLRenderPassDescriptor* rp = [MTLRenderPassDescriptor new];
        rp.colorAttachments[0].texture = T.msC;
        rp.colorAttachments[0].resolveTexture = T.hdr;
        rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
        rp.colorAttachments[0].storeAction = MTLStoreActionMultisampleResolve;
        rp.depthAttachment.texture = T.msD;
        rp.depthAttachment.resolveTexture = T.dep;
        rp.depthAttachment.loadAction = MTLLoadActionClear;
        rp.depthAttachment.clearDepth = 0;
        rp.depthAttachment.storeAction = MTLStoreActionMultisampleResolve;
        rp.depthAttachment.depthResolveFilter = MTLMultisampleDepthResolveFilterMax;
        id<MTLRenderCommandEncoder> r = [cb renderCommandEncoderWithDescriptor:rp];
        [r setCullMode:MTLCullModeNone];
        [r setDepthStencilState:dWrite];
        [r setVertexBytes:&F length:sizeof F atIndex:0];
        [r setFragmentBytes:&F length:sizeof F atIndex:0];
        auto mesh = [&](int a, int z) {
            [r setRenderPipelineState:PL.tree];
            [r setVertexBuffer:bMV offset:0 atIndex:1];
            id<MTLTexture> tx[7] = {tBG, tSM, tNT, tFb, tWM, vLight, RSM};
            [r setFragmentTextures:tx withRange:NSMakeRange(0, 7)];
            for (int m = a; m < z; m++)
                if (!bucket[m].empty()) {
                    [r setVertexBuffer:S.inst offset:off[m] * sizeof(TInst) atIndex:2];
                    [r drawIndexedPrimitives:MTLPrimitiveTypeTriangle
                                  indexCount:mr[m].n
                                   indexType:MTLIndexTypeUInt32
                                 indexBuffer:bMI
                           indexBufferOffset:mr[m].i * 4
                               instanceCount:bucket[m].size()
                                  baseVertex:mr[m].v
                                baseInstance:0];
                }
        };
        { // rider: one quad over his bounds, marched per pixel
            F4 q = {1, 1, -1, -1};
            bool full = false;
            for (int k = 0; k < 8; k++) {
                V3 p = v3(k & 1 ? hi.x : lo.x, k & 2 ? hi.y : lo.y, k & 4 ? hi.z : lo.z) - cp;
                float z = dot(p, cam.f);
                if (z < .15f) {
                    full = true;
                    break;
                }
                float x = dot(p, cam.r) / z / cam.tanH, y = dot(p, cam.u) / z / (cam.tanH * asp);
                q.x = mn(q.x, x);
                q.y = mn(q.y, y);
                q.z = mx(q.z, x);
                q.w = mx(q.w, y);
            }
            if (full)
                q = {-1, -1, 1, 1};
            q = {mx(-1, q.x - .004f), mx(-1, q.y - .006f), mn(1, q.z + .004f), mn(1, q.w + .006f)};
            if (q.x < q.z && q.y < q.w) {
                [r setRenderPipelineState:PL.rider];
                [r setVertexBytes:&q length:sizeof q atIndex:1];
                [r setFragmentBuffer:S.prim offset:0 atIndex:1];
                [r setFragmentBuffer:S.tiles offset:sunTiles * sizeof(RiderTile) atIndex:2];
                id<MTLTexture> tx[4] = {tNT, tSM, RSM, vLight};
                [r setFragmentTextures:tx withRange:NSMakeRange(0, 4)];
                [r drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
            }
        }
        mesh(0, NMESH);
        {
            [r setRenderPipelineState:PL.ter];
            [r setVertexBytes:&G length:sizeof G atIndex:1];
            [r setFragmentBytes:&G length:sizeof G atIndex:1];
            [r setVertexBuffer:S.patch offset:0 atIndex:2];
            id<MTLTexture> vt[5] = {tC, tW, tTL, tTrail, tPack},
                           ft[11] = {tCN, tFC, tTL, tTrail, tSM, RSM, vLight, tFb, tNT, tShade, tPack};
            [r setVertexTextures:vt withRange:NSMakeRange(0, 5)];
            [r setFragmentTextures:ft withRange:NSMakeRange(0, 11)];
            if (np)
                [r drawIndexedPrimitives:MTLPrimitiveTypeTriangle
                              indexCount:6144
                               indexType:MTLIndexTypeUInt16
                             indexBuffer:bPatchI
                       indexBufferOffset:0
                           instanceCount:(NSUInteger)np];
        }
        if (!bucket[IMP].empty()) {
            [r setRenderPipelineState:PL.imp];
            [r setVertexBytes:impDim length:sizeof impDim atIndex:1];
            [r setVertexBuffer:S.inst offset:off[IMP] * sizeof(TInst) atIndex:2];
            id<MTLTexture> tx[4] = {tImA, tImB, tSM, tFb};
            [r setFragmentTextures:tx withRange:NSMakeRange(0, 4)];
            [r drawPrimitives:MTLPrimitiveTypeTriangleStrip
                  vertexStart:0
                  vertexCount:4
                instanceCount:bucket[IMP].size()];
        }
        {
            [r setRenderPipelineState:PL.far];
            [r setVertexBuffer:bFarV offset:0 atIndex:1];
            [r setFragmentTexture:tFC atIndex:0];
            [r setFragmentTexture:tFb atIndex:1];
            const int SC = COLS / SECT;
            const FarLod& L = farLod[ql.farLod];
            float rin = .90f * mn(mn(-F.clip.x, F.clip.x + F.clip.z), mn(PCZ - F.clip.y, F.clip.y + F.clip.z - PCZ));
            int b0 = rin > 200 ? std::max(0, std::min(L.bands - 1, (int)(ringV(rin) * (ROWS - 1) / L.rs) - 1))
                               : 0; // rings wholly under the near terrain are never sent
            const NSUInteger per = (NSUInteger)(SC / L.cs) * 6, ic = (NSUInteger)(L.bands - b0) * per,
                             io = (NSUInteger)b0 * per * 4;
            for (int k = 0; k < SECT; k++) {
                bool on = false;
                for (int a = 0; a < 5 && !on; a++)
                    for (float rad : {900.f, 2500.f, 8000.f, 40000.f}) {
                        float an = ((k + a * .25f) / SECT - .5f) * 2 * PI;
                        if (vis(rad * std::sin(an), PCZ + rad * std::cos(an), 90 + rad * .04f)) {
                            on = true;
                            break;
                        }
                    }
                if (on) {
                    [r drawIndexedPrimitives:MTLPrimitiveTypeTriangle
                                  indexCount:ic
                                   indexType:MTLIndexTypeUInt32
                                 indexBuffer:L.b
                           indexBufferOffset:io
                               instanceCount:1
                                  baseVertex:k * SC
                                baseInstance:0];
                    lastTris += (int)(ic / 3);
                }
            }
        }
        [r setDepthStencilState:dRead];
        [r setRenderPipelineState:PL.sky];
        [r setFragmentTexture:tSky atIndex:0];
        [r drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        if (pow && pg.count) {
            [r setRenderPipelineState:PL.grain];
            [r setVertexBuffer:bGrain offset:0 atIndex:1];
            [r drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4 instanceCount:pg.count];
        }
        [r setRenderPipelineState:PL.flake];
        [r drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4 instanceCount:FLAKES];
        [r endEncoding];

        e = [cb computeCommandEncoder];
        [e setBytes:&F length:sizeof F atIndex:0];
        {
            id<MTLTexture> tx[7] = {T.dep, vDens, vLight, vOcc, tNT, tSM, T.pow};
            [e setTextures:tx withRange:NSMakeRange(0, 7)];
            d2(e, PL.pow, T.pow.width, T.pow.height);
        }
        auto down = [&](id<MTLTexture> a, id<MTLTexture> o) {
            [e setTexture:a atIndex:0];
            [e setTexture:o atIndex:1];
            d2(e, kDown, o.width, o.height);
        };
        auto blur = [&](id<MTLTexture> a, id<MTLTexture> o, float x, float y, float sg) {
            F4 u = {x, y, sg, 0};
            [e setBytes:&u length:sizeof u atIndex:0];
            [e setTexture:a atIndex:0];
            [e setTexture:o atIndex:1];
            d2(e, kBlur, o.width, o.height);
        };
        float un = T.W / 1920.f;
        down(T.hdr, T.b0);
        blur(T.b0, T.b1, 1, 0, mx(.8f, 3.2f * un));
        blur(T.b1, T.b0, 0, 1, mx(.8f, 3.2f * un));
        down(T.b0, T.c0);
        blur(T.c0, T.c1, 1, 0, mx(.8f, 6 * un));
        blur(T.c1, T.c0, 0, 1, mx(.8f, 6 * un));

        PostU U;
        float sz = dot(sun, cam.f), sx = 0, sy = 0, sv = 0;
        if (sz > .08f) {
            sx = dot(sun, cam.r) / sz / cam.tanH;
            sy = dot(sun, cam.u) / sz / (cam.tanH * asp);
            sv = 1 - ss(1.0f, 1.7f, mx(std::fabs(sx), std::fabs(sy)));
        }
        U.a = {.41f, (float)(frameNo & 1023), .14f, 1.13f};
        U.b = {sx, sy, sv, fade};
        [e setBytes:&U length:sizeof U atIndex:0];
        [e setTexture:T.b0 atIndex:0];
        [e setTexture:T.b1 atIndex:1];
        d2(e, PL.shaft, T.b1.width, T.b1.height);
        [e endEncoding];
        // finishing runs at the internal size; a larger window gets one cheap upscale, with the lettering drawn over it at full sharpness
        const bool direct = (int)target.width <= T.W + 2;
        MTLRenderPassDescriptor* fp = [MTLRenderPassDescriptor new];
        fp.colorAttachments[0].texture = direct ? target : T.ldr;
        fp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
        fp.colorAttachments[0].storeAction = MTLStoreActionStore;
        r = [cb renderCommandEncoderWithDescriptor:fp];
        [r setRenderPipelineState:PL.fin];
        [r setVertexBytes:&U length:sizeof U atIndex:0];
        [r setVertexTexture:T.dep atIndex:0];
        [r setFragmentBytes:&U length:sizeof U atIndex:0];
        {
            id<MTLTexture> tx[6] = {T.hdr, T.b0, T.c0, T.pow, T.dep, T.b1};
            [r setFragmentTextures:tx withRange:NSMakeRange(0, 6)];
        }
        [r drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        if (!direct) {
            [r endEncoding];
            fp.colorAttachments[0].texture = target;
            r = [cb renderCommandEncoderWithDescriptor:fp];
            [r setRenderPipelineState:pUp];
            [r setFragmentTexture:T.ldr atIndex:0];
            [r drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        }
        size_t nu = std::min<size_t>(ui.q.size(), 2048);
        if (nu && ui.atlas) {
            memcpy(S.ui.contents, ui.q.data(), nu * sizeof(UIQ));
            F4 z = {(float)target.width, (float)target.height, 0, 0};
            [r setRenderPipelineState:pUI];
            [r setVertexBuffer:S.ui offset:0 atIndex:0];
            [r setVertexBytes:&z length:sizeof z atIndex:1];
            [r setFragmentTexture:ui.atlas atIndex:0];
            [r drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4 instanceCount:nu];
        }
        [r endEncoding];
    }
};
