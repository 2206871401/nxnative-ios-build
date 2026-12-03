// Bridging header for Swift launcher, Zip64 zlib streaming, and runtime preparation.
#import "CloudSaves.h"
#import "DmGameMenu.h"
#import "DmRotation.h"
#include "save_sync.h"
#include "dm_pack_crypto.h"
#include <zlib.h>

int front_screen_max_fps(void);
const char *front_ios_romfs_marker(void);
const char *front_ios_expected_msl_chain(void);
int front_ios_romfs_image_valid(const char *path);
int front_ios_msl_image_valid(const char *path);
int front_ios_prepare_runtime(void);
