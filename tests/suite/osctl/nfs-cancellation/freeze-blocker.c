/*
 * Hold one container task in a killable kernel wait. After the listener
 * receives the notification the cgroup freezer cannot interrupt this wait,
 * but killing the container still releases it. No external helper is needed.
 */
#include <linux/filter.h>
#include <linux/seccomp.h>
#include <stddef.h>
#include <stdio.h>
#include <sys/ioctl.h>
#include <sys/prctl.h>
#include <sys/syscall.h>
#include <unistd.h>

static void fail(const char *operation)
{
	perror(operation);
	_exit(1);
}

int main(void)
{
	struct sock_filter filter[] = {
		BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, nr)),
		BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, SYS_getppid, 0, 1),
		BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_USER_NOTIF),
		BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ALLOW),
	};
	struct sock_fprog program = {
		.len = sizeof(filter) / sizeof(filter[0]),
		.filter = filter,
	};
	struct seccomp_notif request = { 0 };
	int listener;
	pid_t child;

	if (prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0))
		fail("no_new_privs");
	listener = syscall(SYS_seccomp, SECCOMP_SET_MODE_FILTER,
			   SECCOMP_FILTER_FLAG_NEW_LISTENER |
			   SECCOMP_FILTER_FLAG_WAIT_KILLABLE_RECV, &program);
	if (listener < 0)
		fail("seccomp");

	child = fork();
	if (child < 0)
		fail("fork");
	if (child == 0) {
		close(listener);
		syscall(SYS_getppid);
		_exit(1);
	}

	/* Outlive the stop deadline, but release the waiter if setup fails. */
	alarm(180);
	if (ioctl(listener, SECCOMP_IOCTL_NOTIF_RECV, &request))
		fail("receive notification");
	if (request.pid != (unsigned int)child)
		return 1;
	printf("%d\n", child);
	fflush(stdout);
	for (;;)
		pause();
}
