#ifndef OMARCHY_INSTALLER_SYSTEM_H
#define OMARCHY_INSTALLER_SYSTEM_H

int omarchy_installer_flock(int descriptor, int operation);
int omarchy_synchronize_raw_disk(int descriptor);

#endif
