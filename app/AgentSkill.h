#ifndef YOMADO_AGENT_SKILL_H
#define YOMADO_AGENT_SKILL_H

#import <Foundation/Foundation.h>

// The bundled yomado skill, or nil when this build does not contain one.
static inline NSString *YMAgentSkillFolder(NSString *resourcePath) {
    if (!resourcePath.length) return nil;
    NSString *folder = [resourcePath stringByAppendingPathComponent:@"skills/yomado"];
    BOOL directory = YES;
    NSString *skill = [folder stringByAppendingPathComponent:@"SKILL.md"];
    if (![NSFileManager.defaultManager fileExistsAtPath:skill isDirectory:&directory] || directory) return nil;
    return folder;
}

// Setup text a person pastes to a local agent. It names this copy of the app,
// so the agent reads the skill that matches the installed version. English,
// like the skill itself, because its reader is the agent.
static inline NSString *YMAgentSkillSetupText(NSString *skillFolder, NSString *executablePath) {
    if (!skillFolder.length || !executablePath.length) return nil;
    return [NSString stringWithFormat:
        @"Set up the yomado skill so you can prepare your own virtual work screen on this Mac.\n"
        @"\n"
        @"- Skill folder: %@\n"
        @"- yomado command: %@\n"
        @"\n"
        @"Copy the skill folder into your skills directory (for Codex, ~/.codex/skills/yomado), "
        @"or read its SKILL.md directly if you have no skills directory. "
        @"Use the yomado command above wherever the skill mentions the Yomado executable. "
        @"Follow the skill, and ask me before changing any settings or permissions.\n",
        skillFolder, executablePath];
}

#endif
