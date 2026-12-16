// oxnative.dll - OX's native engine fixes for Splitgate 2 (exe CL-643074, UE 5.5.4). Loaded with package.loadlib.
// Every fix checks the exact original bytes first and does nothing if they differ. In memory only: the game's files are
// never changed. Result goes to oxnative_status.txt next to the dll.
//
// FIX 1 host-leave crash (2026-12-12 17:46:57). UIpConnection::LowLevelSend, when a send fails:
//     SocketSubsystem = Driver->GetSocketSubsystem();  Error = SocketSubsystem->GetLastErrorCode();
// While a hosted match is torn down the EOS driver has no world, so GetSocketSubsystem() is null -> crash if any player had
// already dropped. We add the missing check: null -> leave the function the same way a successful send does.
//   +0x97fce18  mov rcx,rax / mov rbx,rax        ->  jmp cave
//   +0x97fce82  (int3 padding, 14 bytes)         ->  test rax,rax / je +0x97fce3b / mov rcx,rax / mov rbx,rax / jmp +0x97fce1e
#include <windows.h>
#include <cstdio>
#include <cstring>
static HMODULE self;
struct Patch { const char* what; DWORD rva; int n; BYTE was[16], now[16]; };
static const Patch HOST_LEAVE[] = {
    { "cave", 0x97fce82, 14, { 0xCC,0xCC,0xCC,0xCC,0xCC,0xCC,0xCC,0xCC,0xCC,0xCC,0xCC,0xCC,0xCC,0xCC },
                             { 0x48,0x85,0xC0, 0x74,0xB4, 0x48,0x8B,0xC8, 0x48,0x8B,0xD8, 0xEB,0x8F, 0xCC } },
    { "jump", 0x97fce18, 8,  { 0x48,0x8B,0xC8,0x48,0x8B,0xD8,0x48,0x8B }, { 0xEB,0x68,0xC8,0x48,0x8B,0xD8,0x48,0x8B } } };
static const char* apply(BYTE* base, SIZE_T size, const Patch* p, int count) {
    int done = 0;
    for (int i = 0; i < count; i++) { if (p[i].rva + p[i].n > size) return "SKIPPED: different game version";
        if (!memcmp(base + p[i].rva, p[i].now, p[i].n)) done++;
        else if (memcmp(base + p[i].rva, p[i].was, p[i].n)) return "SKIPPED: different game version"; }
    if (done == count) return "already on";
    for (int i = 0; i < count; i++) { DWORD old; BYTE* at = base + p[i].rva;      // cave first, the jump to it last
        if (!VirtualProtect(at, p[i].n, PAGE_EXECUTE_READWRITE, &old)) return "FAILED: memory is locked";
        if (p[i].n == 8) { LONG64 v; memcpy(&v, p[i].now, 8); InterlockedExchange64((LONG64*)at, v); }   // 8-byte aligned: one atomic write
        else memcpy(at, p[i].now, p[i].n);
        VirtualProtect(at, p[i].n, old, &old); FlushInstructionCache(GetCurrentProcess(), at, p[i].n); }
    return "ON"; }
extern "C" __declspec(dllexport) int ox_apply_fixes(void*) {      // a lua_CFunction that takes and returns nothing
    BYTE* base = (BYTE*)GetModuleHandleA("PortalWars2-Win64-Shipping.exe"); const char* r = "SKIPPED: game exe not found";
    if (base) { IMAGE_NT_HEADERS* nt = (IMAGE_NT_HEADERS*)(base + ((IMAGE_DOS_HEADER*)base)->e_lfanew); r = apply(base, nt->OptionalHeader.SizeOfImage, HOST_LEAVE, 2); }
    wchar_t path[600]; DWORD n = GetModuleFileNameW(self, path, 580); while (n && path[n - 1] != L'\\') n--; wcscpy(path + n, L"oxnative_status.txt");
    if (FILE* f = _wfopen(path, L"w")) { fprintf(f, "host-leave crash fix: %s\n", r); fclose(f); }
    return 0; }
// Window title + icon (2026-12-15): reads oxwindow.txt next to the dll (line 1 = title, line 2 = path of an .ico; either may be
// empty). Only the running game's own window changes; the exe and its files don't. Called from the game thread.
static BOOL CALLBACK findWindow(HWND h, LPARAM out) {
    DWORD pid = 0; wchar_t cls[64] = L""; GetWindowThreadProcessId(h, &pid); GetClassNameW(h, cls, 64);
    if (pid == GetCurrentProcessId() && IsWindowVisible(h) && !GetWindow(h, GW_OWNER) && !wcscmp(cls, L"UnrealWindow")) { *(HWND*)out = h; return FALSE; }
    return TRUE; }
extern "C" __declspec(dllexport) int ox_apply_window(void*) {
    static HICON big, small_; wchar_t dir[600]; DWORD n = GetModuleFileNameW(self, dir, 560); while (n && dir[n - 1] != L'\\') n--; dir[n] = 0;
    wchar_t path[640]; swprintf(path, 640, L"%ls%ls", dir, L"oxwindow.txt"); char raw[2048] = ""; const char* r = "no window yet"; HWND w = 0;
    if (FILE* f = _wfopen(path, L"rb")) { raw[fread(raw, 1, sizeof raw - 1, f)] = 0; fclose(f); }
    wchar_t text[2048] = L""; MultiByteToWideChar(CP_UTF8, 0, raw, -1, text, 2048);
    wchar_t* ico = wcschr(text, L'\n'); if (ico) { *ico++ = 0; ico[wcscspn(ico, L"\r\n")] = 0; } text[wcscspn(text, L"\r\n")] = 0;
    EnumWindows(findWindow, (LPARAM)&w);
    if (w) { r = "ok"; if (text[0]) SetWindowTextW(w, text);
        if (ico && ico[0]) { HICON b = (HICON)LoadImageW(0, ico, IMAGE_ICON, 256, 256, LR_LOADFROMFILE), s = (HICON)LoadImageW(0, ico, IMAGE_ICON, 32, 32, LR_LOADFROMFILE);
            if (b) { SendMessageW(w, WM_SETICON, ICON_BIG, (LPARAM)b); if (s) SendMessageW(w, WM_SETICON, ICON_SMALL, (LPARAM)s);
                if (big) DestroyIcon(big); if (small_) DestroyIcon(small_); big = b; small_ = s; } else r = "icon file could not be read"; } }
    swprintf(path, 640, L"%ls%ls", dir, L"oxwindow_status.txt"); if (FILE* f = _wfopen(path, L"w")) { fprintf(f, "%s\n", r); fclose(f); }
    return 0; }
BOOL WINAPI DllMain(HINSTANCE h, DWORD why, LPVOID) { if (why == DLL_PROCESS_ATTACH) { self = h; DisableThreadLibraryCalls(h); } return TRUE; }
