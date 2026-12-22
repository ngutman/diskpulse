#include <sys/fcntl.h>

// Swift compiler and SDK versions can differ. Check the SDK itself.
static inline int diskPulseBusyFlag(void) {
#ifdef AT_NODELETEBUSY
    return AT_NODELETEBUSY;
#else
    return 0;
#endif
}
