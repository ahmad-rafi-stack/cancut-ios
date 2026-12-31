// Titik masuk utama CanCut iOS.
// winit 0.30 memanggil UIApplicationMain secara internal di dalam eframe::run_native(),
// jadi inisialisasi awal dilakukan di sini sebelum menyerahkan kendali ke Rust.
#import <Foundation/Foundation.h>

extern void cancut_ios_early_init(void);
extern void cancut_ios_main(void);

int main(int argc, char *argv[]) {
    (void)argc;
    (void)argv;
    @autoreleasepool {
        cancut_ios_early_init();
    }
    cancut_ios_main();
    return 0;
}
