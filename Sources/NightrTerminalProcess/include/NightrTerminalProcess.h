#ifndef NIGHTR_TERMINAL_PROCESS_H
#define NIGHTR_TERMINAL_PROCESS_H

/* Run one foreground installer. Returns errno on failure, otherwise writes
 * the child's shell exit status. The caller exclusively owns terminal input. */
int nightr_run_in_terminal(char *const argv[], unsigned timeout_seconds,
                           unsigned cleanup_seconds, int *exit_status);

/* Hand an interactive editor the terminal without an installer deadline. */
int nightr_exec_in_terminal(char *const argv[]);

#endif
