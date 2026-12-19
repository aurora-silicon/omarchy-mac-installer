#include "OmarchyInstallerSystem.h"

#include <errno.h>
#include <string.h>
#include <sys/disk.h>
#include <sys/file.h>
#include <sys/ioctl.h>

int omarchy_installer_flock(int descriptor, int operation) {
  return flock(descriptor, operation);
}

int omarchy_synchronize_raw_disk(int descriptor) {
  dk_synchronize_t sync;
  memset(&sync, 0, sizeof(sync));
  while (ioctl(descriptor, DKIOCSYNCHRONIZE, &sync) < 0) {
    if (errno == EINTR) {
      continue;
    }
    return -1;
  }
  return 0;
}
