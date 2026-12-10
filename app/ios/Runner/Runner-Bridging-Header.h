#import "GeneratedPluginRegistrant.h"

// 嵌在应用里的 AgentKernel（app/native/di_ak）：JSON 进，JSON 出；返回的字符串用 di_ak_free 释放。
char *di_ak_call(const char *req);
void di_ak_free(char *p);
