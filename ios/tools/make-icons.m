// Kozo's app icons, drawn from docs/logo.svg's geometry (its 512-unit square scaled to 1024 px): the Twin Sheets mark on
// its charcoal ground, full bleed and square (the system rounds its corners), opaque (no alpha channel: App Store
// Connect refuses an icon with one), Light and Dark. Deterministic: the same bytes on every run (CoreGraphics, no time
// or metadata written). Built and run on the Mac by scripts/build-ios-app.sh:
//
//   make-icons OUT_DIR      # -> OUT_DIR/AppIcon-Light.png, OUT_DIR/AppIcon-Dark.png
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#import <ImageIO/ImageIO.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

typedef struct {
  uint32_t ground, left, caret, right, flap, crease;
} Inks;

static void fill(CGContextRef c, uint32_t rgb, double alpha) {
  CGContextSetRGBFillColor(c, ((rgb >> 16) & 0xFF) / 255.0, ((rgb >> 8) & 0xFF) / 255.0, (rgb & 0xFF) / 255.0, alpha);
  CGContextFillPath(c);
}

/// docs/logo.svg, path for path (its clip square left out: the system masks the icon).
static void draw(CGContextRef c, Inks k) {
  CGContextSetRGBFillColor(c, ((k.ground >> 16) & 0xFF) / 255.0, ((k.ground >> 8) & 0xFF) / 255.0, (k.ground & 0xFF) / 255.0, 1);
  CGContextFillRect(c, CGRectMake(0, 0, 512, 512));
  // left sheet: M 118,128 L 250,128 L 250,384 L 118,384 C 106,384 96,374 96,362 L 96,150 C 96,138 106,128 118,128 Z
  CGContextMoveToPoint(c, 118, 128);
  CGContextAddLineToPoint(c, 250, 128);
  CGContextAddLineToPoint(c, 250, 384);
  CGContextAddLineToPoint(c, 118, 384);
  CGContextAddCurveToPoint(c, 106, 384, 96, 374, 96, 362);
  CGContextAddLineToPoint(c, 96, 150);
  CGContextAddCurveToPoint(c, 96, 138, 106, 128, 118, 128);
  CGContextClosePath(c);
  fill(c, k.left, 1);
  // caret: rect x=132 y=164 w=16 h=82 rx=4
  CGPathRef caret = CGPathCreateWithRoundedRect(CGRectMake(132, 164, 16, 82), 4, 4, NULL);
  CGContextAddPath(c, caret);
  CGPathRelease(caret);
  fill(c, k.caret, 1);
  // right sheet: M 262,128 L 364,128 L 416,180 L 416,362 C 416,374 406,384 394,384 L 262,384 Z
  CGContextMoveToPoint(c, 262, 128);
  CGContextAddLineToPoint(c, 364, 128);
  CGContextAddLineToPoint(c, 416, 180);
  CGContextAddLineToPoint(c, 416, 362);
  CGContextAddCurveToPoint(c, 416, 374, 406, 384, 394, 384);
  CGContextAddLineToPoint(c, 262, 384);
  CGContextClosePath(c);
  fill(c, k.right, 1);
  // turned corner: M 364,128 L 364,170 C 364,175.5 368.5,180 374,180 L 416,180 Z
  CGContextMoveToPoint(c, 364, 128);
  CGContextAddLineToPoint(c, 364, 170);
  CGContextAddCurveToPoint(c, 364, 175.5, 368.5, 180, 374, 180);
  CGContextAddLineToPoint(c, 416, 180);
  CGContextClosePath(c);
  fill(c, k.flap, 1);
  // its crease: M 364,180 L 416,180 L 416,192 L 364,180 Z, at 45 %
  CGContextMoveToPoint(c, 364, 180);
  CGContextAddLineToPoint(c, 416, 180);
  CGContextAddLineToPoint(c, 416, 192);
  CGContextClosePath(c);
  fill(c, k.crease, 0.45);
}

static BOOL write_icon(NSString *path, Inks k) {
  const size_t side = 1024;
  CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
  // (no alpha: RGB, the fourth byte skipped)
  CGContextRef c = CGBitmapContextCreate(NULL, side, side, 8, side * 4, srgb, kCGImageAlphaNoneSkipLast | kCGBitmapByteOrderDefault);
  CGContextSetShouldAntialias(c, true);
  CGContextSetInterpolationQuality(c, kCGInterpolationHigh);
  // the SVG's y runs down: flipped, and 512 units to 1024 px
  CGContextTranslateCTM(c, 0, side);
  CGContextScaleCTM(c, side / 512.0, -(double)side / 512.0);
  draw(c, k);
  CGImageRef img = CGBitmapContextCreateImage(c);
  CGImageDestinationRef d = CGImageDestinationCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:path],
                                                            (__bridge CFStringRef)UTTypePNG.identifier, 1, NULL);
  CGImageDestinationAddImage(d, img, NULL);
  BOOL ok = CGImageDestinationFinalize(d);
  CFRelease(d);
  CGImageRelease(img);
  CGContextRelease(c);
  CGColorSpaceRelease(srgb);
  return ok;
}

int main(int argc, char **argv) {
  @autoreleasepool {
    if (argc != 2) {
      fprintf(stderr, "usage: make-icons OUT_DIR\n");
      return 2;
    }
    NSString *out = @(argv[1]);
    [NSFileManager.defaultManager createDirectoryAtPath:out withIntermediateDirectories:YES attributes:nil error:NULL];
    // Light: docs/logo.svg's own inks.
    Inks light = {0x1C1A17, 0xFAF7F0, 0xD9A06A, 0xE9DFC9, 0xFAF7F0, 0xC9BC9F};
    // Dark: the same mark on a deeper ground (the Paper colorset's dark, #181715, a step down), its sheets a shade
    // dimmer, as the system's dark icons are.
    Inks dark = {0x0F0E0C, 0xE8E3D8, 0xC98F5C, 0xCFC4AD, 0xE8E3D8, 0xA89C82};
    if (!write_icon([out stringByAppendingPathComponent:@"AppIcon-Light.png"], light) ||
        !write_icon([out stringByAppendingPathComponent:@"AppIcon-Dark.png"], dark)) {
      fprintf(stderr, "make-icons: could not write the icons\n");
      return 1;
    }
    return 0;
  }
}
