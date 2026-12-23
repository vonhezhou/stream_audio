import Foundation

// 只跟随启动时指定的压测子进程。一个进程结束后不再采集该编号。
var pids = CommandLine.arguments.dropFirst().map { Int32($0)! }
let size = Int32(MemoryLayout<proc_taskinfo>.size)
func micros() -> Int64 { Int64(Date().timeIntervalSince1970 * 1000000) }
print("beginUs,endUs,pid,rssBytes,faults,pageins,cowFaults,contextSwitches")
while !pids.isEmpty {
  pids = pids.filter { pid in
    var info = proc_taskinfo()
    let start = micros()
    guard proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &info, size) == size else { return false }
    let end = micros()
    print("\(start),\(end),\(pid),\(info.pti_resident_size),\(info.pti_faults),\(info.pti_pageins),\(info.pti_cow_faults),\(info.pti_csw)")
    return true
  }
  fflush(stdout)
  if !pids.isEmpty { Thread.sleep(forTimeInterval: 1) }
}
