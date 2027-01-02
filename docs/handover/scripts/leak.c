/* Memory of a process that runs lvm commands as the mirror plugin does. */
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

static void
show(const char *when, int i)
{
	char cmd[128];

	printf("%s %d: rss vsz ", when, i);
	fflush(stdout);
	snprintf(cmd, sizeof(cmd), "/bin/ps -o rss= -o vsz= -p %d", getpid());
	system(cmd);
}

int
main(int argc, char **argv)
{
	void *(*init)(void);
	int (*run)(void *, const char *);
	void *so, *h;
	int i;

	if (argc != 4 || (so = dlopen(argv[1], RTLD_NOW)) == NULL)
		return 2;
	init = (void *(*)(void))dlsym(so, "lvm2_init");
	run = (int (*)(void *, const char *))dlsym(so, "lvm2_run");
	h = init();
	if (atoi(argv[3]))
		run(h, "_memlock_inc");
	show("start", 0);
	for (i = 1; i <= 10; i++) {
		run(h, argv[2]);
		if (i <= 2 || i == 10)
			show("after", i);
	}
	return 0;
}
