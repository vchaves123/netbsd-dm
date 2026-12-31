/*
 * limit: run a command, but not for longer than this.
 *
 *	limit [-p file] seconds command [argument ...]
 *
 * timeout(1) waits for ever for a command that is stuck in the kernel, and the
 * shell starts background commands with SIGINT ignored.  Here the command gets
 * a session of its own with default signals, so that "kill -INT -pid", with
 * the pid left in the file given with -p, does what Ctrl-C does.  If it is this
 * program that gets a signal, the command is killed, so that nothing is left.
 * Files other than the first three are for this program only, such as the locks
 * of the tests: lvm would complain.
 *
 * Exit status: that of the command, 128 + n if signal n ended it, 124 if it
 * took too long, 127 if it cannot be run.
 */

#include <sys/types.h>
#include <sys/wait.h>

#include <err.h>
#include <errno.h>
#include <signal.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>
#include <unistd.h>

static volatile sig_atomic_t caught;

static void
catch(int sig)
{

	caught = sig;
}

static time_t
now(void)
{
	struct timespec ts;

	clock_gettime(CLOCK_MONOTONIC, &ts);
	return ts.tv_sec;
}

static void run(char **) __attribute__((__noreturn__));
static void
run(char **argv)
{
	static const int sig[] = { SIGHUP, SIGINT, SIGQUIT, SIGPIPE, SIGTERM };
	sigset_t none;
	size_t i;

	setsid();
	for (i = 0; i < sizeof(sig) / sizeof(sig[0]); i++)
		signal(sig[i], SIG_DFL);
	sigemptyset(&none);
	sigprocmask(SIG_SETMASK, &none, NULL);
	closefrom(3);
	execvp(argv[0], argv);
	warn("%s", argv[0]);
	_exit(127);
}

int
main(int argc, char **argv)
{
	static const int stop[] = { SIGHUP, SIGINT, SIGTERM };
	const struct timespec tick = { 0, 5 * 1000 * 1000 };
	const char *pidfile = NULL;
	bool killed = false;
	time_t end;
	pid_t pid, r;
	char *rest;
	FILE *f;
	size_t i;
	int c, seconds, status;

	/* POSIXLY: the options of the command are not ours. */
	while ((c = getopt(argc, argv, "+p:")) != -1) {
		if (c != 'p')
			return 127;
		pidfile = optarg;
	}
	argc -= optind;
	argv += optind;
	if (argc < 2 || (seconds = (int)strtol(argv[0], &rest, 10)) <= 0 ||
	    *rest != '\0')
		errx(127, "usage: limit [-p file] seconds command [...]");

	/* What was started in the background has no part in a Ctrl-C. */
	for (i = 0; i < sizeof(stop) / sizeof(stop[0]); i++)
		if (signal(stop[i], catch) == SIG_IGN)
			signal(stop[i], SIG_IGN);

	end = now() + seconds + 1;
	switch (pid = fork()) {
	case -1:
		err(127, "fork");
	case 0:
		run(argv + 1);
	default:
		break;
	}
	if (pidfile != NULL && ((f = fopen(pidfile, "w")) == NULL ||
	    fprintf(f, "%d\n", (int)pid) < 0 || fclose(f) != 0)) {
		warn("%s", pidfile);
		kill(pid, SIGKILL);
	}

	while ((r = waitpid(pid, &status, WNOHANG)) != pid) {
		if (r == -1 && errno != EINTR)
			err(127, "waitpid");
		if (killed && now() >= end) {
			warnx("%s is stuck, even kill -9 does nothing",
			    argv[1]);
			return 124;
		}
		if (!killed && (caught != 0 || now() >= end)) {
			killed = true;
			kill(-pid, SIGKILL);
			kill(pid, SIGKILL);	/* before it had its session */
			end = now() + 5;
		}
		nanosleep(&tick, NULL);
	}
	if (killed)
		return caught != 0 ? 128 + caught : 124;
	return WIFSIGNALED(status) ? 128 + WTERMSIG(status) :
	    WEXITSTATUS(status);
}
