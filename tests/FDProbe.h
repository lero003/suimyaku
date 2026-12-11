#include "../app/Config/Filesystem.h"
#include <sys/socket.h>
#include <sys/uio.h>
#include <string.h>

// Darwin's CMSG_DATA/LEN/SPACE macros are not imported by Swift.
static inline ssize_t sendApprovedFD(int socket, int fd) {
    union {
        struct cmsghdr header;
        unsigned char bytes[CMSG_SPACE(sizeof(int))];
    } control = {0};
    char marker = 'F';
    struct iovec iov = { &marker, 1 };
    struct msghdr message = {0};
    message.msg_iov = &iov;
    message.msg_iovlen = 1;
    message.msg_control = control.bytes;
    message.msg_controllen = sizeof(control.bytes);
    struct cmsghdr *header = CMSG_FIRSTHDR(&message);
    header->cmsg_level = SOL_SOCKET;
    header->cmsg_type = SCM_RIGHTS;
    header->cmsg_len = CMSG_LEN(sizeof(int));
    memcpy(CMSG_DATA(header), &fd, sizeof(int));
    return sendmsg(socket, &message, 0);
}
