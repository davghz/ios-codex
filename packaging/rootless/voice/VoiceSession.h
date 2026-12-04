#pragma once

#ifdef __cplusplus
extern "C" {
#endif
// Run one Codex voice session off the main thread. The caller owns both FDs
// and can shut down its socket to end the session. Returns a helper exit code.
int CodexVoiceRun(int inputFD, int outputFD);
// The foreground host marks each consented session before dispatching its worker.
void CodexVoicePrepareAudio(void);
void CodexVoiceDisableAudio(void);
#ifdef __cplusplus
}
#endif
