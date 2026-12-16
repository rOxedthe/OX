// Maps the real game exe (without running it), applies the fix, then EXECUTES the patched piece with a null and a real answer.
#include <windows.h>
#include <cstdio>
#include <cstring>
int main(int, char** a) {
    BYTE* b = (BYTE*)LoadLibraryExA(a[1], 0, DONT_RESOLVE_DLL_REFERENCES); if (!b) { printf("map failed %lu\n", GetLastError()); return 1; }
    HMODULE d = LoadLibraryA("oxnative.dll"); auto f = (int (*)(void*))(void*)GetProcAddress(d, "ox_apply_fixes");
    for (int i = 0; i < 2; i++) { f(0); char s[200] = ""; FILE* o = fopen("oxnative_status.txt", "r"); fgets(s, 200, o); fclose(o); printf("run %d: %s", i + 1, s); }
    FILE* o = fopen("patched.bin", "wb"); fwrite(b + 0x97fce18, 1, 0x80, o); fclose(o);
    // copy the region and turn the two exits into "return 0" (skipped) / "return 1" (continues normally)
    BYTE* c = (BYTE*)VirtualAlloc(0, 4096, MEM_COMMIT, PAGE_EXECUTE_READWRITE); memcpy(c, b + 0x97fce18, 0x80);
    BYTE r0[] = { 0x31,0xC0,0x5B,0xC3 }, r1[] = { 0xB8,1,0,0,0,0x5B,0xC3 }; memcpy(c + 0x23, r0, 4); memcpy(c + 6, r1, 7);
    BYTE* e = c + 512; BYTE in[] = { 0x53, 0x48,0x89,0xC8, 0xE9,0,0,0,0 }; *(int*)(in + 5) = (int)(c - (e + 9)); memcpy(e, in, 9);   // push rbx; mov rax,rcx; jmp patched
    auto run = (int (*)(void*))(void*)e; int x = 5; int n = run(0), v = run(&x); printf("null answer -> %s\nreal answer -> %s\n", n == 0 ? "skipped safely" : "WRONG", v == 1 ? "continues as before" : "WRONG"); return !(n == 0 && v == 1); }
