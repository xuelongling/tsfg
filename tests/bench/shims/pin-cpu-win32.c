// SPDX-License-Identifier: MIT

#define WIN32_LEAN_AND_MEAN
#define _WIN32_WINNT 0x0A00
#include <windows.h>

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>
#include <wctype.h>

static int parse_cpu_index(const wchar_t **cursor, unsigned int *out_idx) {
  const wchar_t *p = *cursor;
  if (!iswdigit(*p)) return 0;
  unsigned long val = 0;
  while (iswdigit(*p)) {
    val = val * 10ul + (unsigned long)(*p - L'0');
    if (val >= (unsigned long)(sizeof(DWORD_PTR) * 8)) return 0;
    p++;
  }
  *cursor = p;
  *out_idx = (unsigned int)val;
  return 1;
}

static int parse_cpu_mask(const wchar_t *spec, DWORD_PTR sys_mask, DWORD_PTR *out_mask) {
  if (!spec || *spec == L'\0' || sys_mask == 0 || !out_mask) return 0;
  const wchar_t *p = spec;
  DWORD_PTR mask = 0;
  for (;;) {
    unsigned int lo = 0;
    unsigned int hi = 0;
    if (!parse_cpu_index(&p, &lo)) return 0;
    hi = lo;
    if (*p == L'-') {
      p++;
      if (!parse_cpu_index(&p, &hi)) return 0;
      if (lo > hi) return 0;
    }
    for (unsigned int bit = lo; bit <= hi; bit++) {
      mask |= ((DWORD_PTR)1 << bit);
    }
    if (*p == L'\0') break;
    if (*p != L',') return 0;
    p++;
    if (*p == L'\0') return 0;
  }
  mask &= sys_mask;
  if (mask == 0) return 0;
  *out_mask = mask;
  return 1;
}

static const wchar_t *skip_whitespace(const wchar_t *p) {
  while (*p == L' ' || *p == L'\t') p++;
  return p;
}

static const wchar_t *skip_one_token(const wchar_t *p) {
  p = skip_whitespace(p);
  if (*p == L'\0') return p;
  int in_quotes = 0;
  while (*p != L'\0') {
    if (*p == L'\\') {
      size_t bs_count = 0;
      while (*p == L'\\') {
        bs_count++;
        p++;
      }
      if (*p == L'"') {
        if ((bs_count % 2) == 0) {
          in_quotes = !in_quotes;
        }
        p++;
      }
      continue;
    }
    if (*p == L'"') {
      in_quotes = !in_quotes;
      p++;
      continue;
    }
    if (!in_quotes && (*p == L' ' || *p == L'\t')) break;
    p++;
  }
  return p;
}

static int handle_query_current(void) {
  DWORD_PTR proc_mask = 0;
  DWORD_PTR sys_mask = 0;
  if (!GetProcessAffinityMask(GetCurrentProcess(), &proc_mask, &sys_mask)) {
    fprintf(stderr, "pin-cpu-win32: GetProcessAffinityMask failed (Win32 %lu)\n", GetLastError());
    return 1;
  }
  DWORD cur_cpu = GetCurrentProcessorNumber();
  printf(
      "{\"status\":\"ok\",\"processMask\":\"0x%llx\",\"systemMask\":\"0x%llx\",\"currentCpu\":%lu}\n",
      (unsigned long long)proc_mask,
      (unsigned long long)sys_mask,
      (unsigned long)cur_cpu);
  fflush(stdout);
  return 0;
}

static int handle_unpin_pid(const wchar_t *pid_str) {
  if (!pid_str || *pid_str == L'\0') {
    fprintf(stderr, "pin-cpu-win32: --unpin-pid requires a numeric PID\n");
    return 2;
  }
  wchar_t *end = NULL;
  unsigned long parsed_pid = wcstoul(pid_str, &end, 10);
  if (end == pid_str || *end != L'\0' || parsed_pid == 0) {
    fprintf(stderr, "pin-cpu-win32: invalid PID '%ls'\n", pid_str);
    return 2;
  }
  HANDLE proc = OpenProcess(PROCESS_QUERY_INFORMATION | PROCESS_SET_INFORMATION, FALSE, (DWORD)parsed_pid);
  if (!proc) {
    fprintf(stderr, "pin-cpu-win32: OpenProcess(%lu) failed (Win32 %lu)\n", parsed_pid, GetLastError());
    return 1;
  }
  DWORD_PTR proc_mask = 0;
  DWORD_PTR sys_mask = 0;
  if (!GetProcessAffinityMask(proc, &proc_mask, &sys_mask)) {
    DWORD err = GetLastError();
    CloseHandle(proc);
    fprintf(stderr, "pin-cpu-win32: GetProcessAffinityMask(%lu) failed (Win32 %lu)\n", parsed_pid, err);
    return 1;
  }
  DWORD_PTR new_mask = proc_mask;
  int restored = 0;
  if (sys_mask != 0 && proc_mask != sys_mask) {
    if (!SetProcessAffinityMask(proc, sys_mask)) {
      DWORD err = GetLastError();
      CloseHandle(proc);
      fprintf(stderr, "pin-cpu-win32: SetProcessAffinityMask(%lu) failed (Win32 %lu)\n", parsed_pid, err);
      return 1;
    }
    new_mask = sys_mask;
    restored = 1;
  }
  CloseHandle(proc);
  printf(
      "{\"status\":\"ok\",\"pid\":%lu,\"prevMask\":\"0x%llx\",\"newMask\":\"0x%llx\",\"restored\":%s}\n",
      parsed_pid,
      (unsigned long long)proc_mask,
      (unsigned long long)new_mask,
      restored ? "true" : "false");
  fflush(stdout);
  return 0;
}

static int handle_run_pinned(const wchar_t *cpu_spec) {
  DWORD_PTR proc_mask = 0;
  DWORD_PTR sys_mask = 0;
  if (!GetProcessAffinityMask(GetCurrentProcess(), &proc_mask, &sys_mask)) {
    fprintf(stderr, "pin-cpu-win32: GetProcessAffinityMask failed (Win32 %lu)\n", GetLastError());
    return 1;
  }
  if (sys_mask != 0 && proc_mask != sys_mask) {
    if (!SetProcessAffinityMask(GetCurrentProcess(), sys_mask)) {
      fprintf(stderr, "pin-cpu-win32: failed to widen self affinity (Win32 %lu)\n", GetLastError());
      return 1;
    }
  }
  DWORD_PTR target_mask = 0;
  if (!parse_cpu_mask(cpu_spec, sys_mask, &target_mask)) {
    fprintf(stderr, "pin-cpu-win32: invalid CPU spec '%ls' for system mask 0x%llx\n",
        cpu_spec ? cpu_spec : L"", (unsigned long long)sys_mask);
    return 2;
  }

  const wchar_t *cmd = GetCommandLineW();
  if (!cmd) {
    fprintf(stderr, "pin-cpu-win32: GetCommandLineW failed\n");
    return 1;
  }
  const wchar_t *p = cmd;
  for (int i = 0; i < 4; i++) {
    p = skip_one_token(p);
  }
  p = skip_whitespace(p);
  if (*p == L'\0') {
    fprintf(stderr, "pin-cpu-win32: missing command after '--'\n");
    return 2;
  }

  size_t tail_len = wcslen(p);
  wchar_t *cmd_buf = (wchar_t *)calloc(tail_len + 1, sizeof(wchar_t));
  if (!cmd_buf) {
    fprintf(stderr, "pin-cpu-win32: out of memory\n");
    return 1;
  }
  wmemcpy(cmd_buf, p, tail_len + 1);

  HANDLE job = CreateJobObjectW(NULL, NULL);
  if (job) {
    JOBOBJECT_EXTENDED_LIMIT_INFORMATION info;
    ZeroMemory(&info, sizeof(info));
    info.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
    if (!SetInformationJobObject(job, JobObjectExtendedLimitInformation, &info, sizeof(info))) {
      CloseHandle(job);
      job = NULL;
    }
  }

  STARTUPINFOW si;
  PROCESS_INFORMATION pi;
  ZeroMemory(&si, sizeof(si));
  si.cb = sizeof(si);
  ZeroMemory(&pi, sizeof(pi));

  BOOL ok = CreateProcessW(NULL, cmd_buf, NULL, NULL, TRUE, CREATE_SUSPENDED, NULL, NULL, &si, &pi);
  DWORD create_err = ok ? ERROR_SUCCESS : GetLastError();
  free(cmd_buf);
  if (!ok) {
    if (job) CloseHandle(job);
    fprintf(stderr, "pin-cpu-win32: CreateProcessW failed (Win32 %lu)\n", create_err);
    return 1;
  }

  if (!SetProcessAffinityMask(pi.hProcess, target_mask)) {
    DWORD err = GetLastError();
    TerminateProcess(pi.hProcess, 1);
    CloseHandle(pi.hThread);
    CloseHandle(pi.hProcess);
    if (job) CloseHandle(job);
    fprintf(stderr, "pin-cpu-win32: SetProcessAffinityMask(0x%llx) failed (Win32 %lu)\n",
        (unsigned long long)target_mask, err);
    return 1;
  }

  if (job) {
    (void)AssignProcessToJobObject(job, pi.hProcess);
  }

  if (ResumeThread(pi.hThread) == (DWORD)-1) {
    DWORD err = GetLastError();
    TerminateProcess(pi.hProcess, 1);
    CloseHandle(pi.hThread);
    CloseHandle(pi.hProcess);
    if (job) CloseHandle(job);
    fprintf(stderr, "pin-cpu-win32: ResumeThread failed (Win32 %lu)\n", err);
    return 1;
  }

  WaitForSingleObject(pi.hProcess, INFINITE);
  DWORD exit_code = 1;
  if (!GetExitCodeProcess(pi.hProcess, &exit_code)) {
    exit_code = 1;
  }
  CloseHandle(pi.hThread);
  CloseHandle(pi.hProcess);
  if (job) CloseHandle(job);
  return (int)exit_code;
}

int wmain(int argc, wchar_t **argv) {
  if (argc == 2 && wcscmp(argv[1], L"--query-current") == 0) {
    return handle_query_current();
  }
  if (argc == 3 && wcscmp(argv[1], L"--unpin-pid") == 0) {
    return handle_unpin_pid(argv[2]);
  }
  if (argc >= 5 && wcscmp(argv[1], L"--cpu") == 0 && wcscmp(argv[3], L"--") == 0) {
    return handle_run_pinned(argv[2]);
  }
  fprintf(stderr,
      "Usage:\n"
      "  pin-cpu-win32 --query-current\n"
      "  pin-cpu-win32 --unpin-pid <pid>\n"
      "  pin-cpu-win32 --cpu <spec> -- <exe> [args...]\n");
  return 2;
}
