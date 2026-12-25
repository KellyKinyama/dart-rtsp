#include <stdatomic.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#ifdef _WIN32
#include <windows.h>
#define EXPORT __declspec(dllexport)
#define SLEEP() Sleep(1)
#else
#include <unistd.h>
#define EXPORT __attribute__((visibility("default")))
#define SLEEP() usleep(1000)
#endif

static atomic_int opens;
static atomic_int closes;
static atomic_int close_started;
static atomic_int hold_close;
static atomic_int fail_read;
static atomic_int hold_read;
static atomic_int read_started;

EXPORT int32_t fake_opens(void) { return atomic_load(&opens); }
EXPORT int32_t fake_closes(void) { return atomic_load(&closes); }
EXPORT int32_t fake_close_started(void) { return atomic_load(&close_started); }
EXPORT void fake_hold_close(int32_t value) { atomic_store(&hold_close, value); }
EXPORT void fake_fail_read(int32_t value) { atomic_store(&fail_read, value); }
EXPORT int32_t fake_read_started(void) { return atomic_load(&read_started); }
EXPORT void fake_hold_read(int32_t value) { atomic_store(&hold_read, value); }

EXPORT int32_t um_camera_count(void) { return 1; }

EXPORT int32_t um_camera_name(int32_t index, char* buffer, int32_t size) {
  const char* name = "synthetic camera";
  int32_t length = (int32_t)strlen(name);
  if (index != 0 || size <= length) return -1;
  memcpy(buffer, name, (size_t)length + 1);
  return length;
}

EXPORT int32_t um_camera_id(int32_t index, char* buffer, int32_t size) {
  return um_camera_name(index, buffer, size);
}

EXPORT void* um_camera_open(int32_t index, int32_t width, int32_t height) {
  (void)width;
  (void)height;
  if (index != 0) return NULL;
  void* camera = malloc(1);
  if (camera) atomic_fetch_add(&opens, 1);
  return camera;
}

EXPORT void um_camera_format(void* camera, int32_t* width, int32_t* height,
                             int32_t* size) {
  (void)camera;
  *width = 320;
  *height = 240;
  *size = 320 * 240 * 4;
}

EXPORT int32_t um_camera_read(void* camera, uint8_t* output, int32_t size) {
  atomic_fetch_add(&read_started, 1);
  while (atomic_load(&hold_read)) SLEEP();
  if (!camera || atomic_load(&fail_read)) return -1;
  memset(output, 127, (size_t)size);
  return size;
}

EXPORT void um_camera_close(void* camera) {
  if (!camera) return;
  atomic_fetch_add(&close_started, 1);
  while (atomic_load(&hold_close)) SLEEP();
  free(camera);
  atomic_fetch_add(&closes, 1);
}
