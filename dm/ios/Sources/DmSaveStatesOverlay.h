// Minimal floating Save States bottom-strip overlay over the live game (iOS / iPadOS / Duo).
#pragma once
#import <UIKit/UIKit.h>

#ifdef __cplusplus
extern "C" {
#endif

void dm_savestates_present_vc(void *hostVC, const char *title);
void dm_savestates_toggle_vc(void *hostVC, const char *title);
void front_savestates_open(void);
void front_savestates_toggle(void);

#ifdef __cplusplus
}
#endif
