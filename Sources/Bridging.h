// C entry points exported by transform/ (Go + esbuild, built as libwctransform.a).
int WCTransformJS(char *src, int srcLen, int isModule, char **out, int *outLen);
void WCFree(char *p);
int WCTransformCSS(char *src, int srcLen, char **out, int *outLen, char **reg, int *regLen);
void WCLowerMediaQuery(char *src, int srcLen, char **out, int *outLen);
