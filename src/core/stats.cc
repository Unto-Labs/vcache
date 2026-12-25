// SPDX-FileCopyrightText: 2026 Unto Labs
// SPDX-License-Identifier: Apache-2.0
#include "core/stats.h"

#include <fcntl.h>
#include <sys/file.h>
#include <unistd.h>

#include <algorithm>
#include <cerrno>
#include <cstdio>
#include <cstdlib>
#include <functional>
#include <iomanip>
#include <locale>
#include <optional>
#include <sstream>
#include <string_view>
#include <utility>
#include <vector>

#include "util/fs.h"
#include "util/log.h"
#include "util/str.h"

namespace vcache::core {
namespace {

constexpr const char* kNames[] = {
    "cache hit (disk)", "cache hit (s3)",   "cache miss",
    "uncacheable",      "compile failed",   "entries stored",
    "store failed",     "preprocess failed",
    "cache media errors", "manifest hits",      "pp hits recorded",
};
static_assert(sizeof(kNames) / sizeof(kNames[0]) ==
                  static_cast<size_t>(Counter::kCount),
              "counter name table out of sync with the Counter enum");

constexpr std::string_view kReasonLinePrefix = "reason\t";

std::string StatsPath(const std::string& cache_dir) {
  return cache_dir + "/stats";
}

std::optional<Counter> CounterFor(Outcome outcome) {
  switch (outcome) {
    case Outcome::kUncacheable: return Counter::kUncacheable;
    case Outcome::kPreprocessFailed: return Counter::kPreprocessFailed;
    case Outcome::kPassthrough: return std::nullopt;
  }
  return std::nullopt;
}

// Strict, so that a damaged count is dropped rather than read as a prefix.
std::optional<uint64_t> ParseCount(const std::string& text) {
  if (text.empty() || text.find_first_not_of("0123456789") != std::string::npos) {
    return std::nullopt;
  }
  errno = 0;
  const uint64_t value = std::strtoull(text.c_str(), nullptr, 10);
  if (errno == ERANGE) return std::nullopt;
  return value;
}

// `fields` is what follows kReasonLinePrefix; anything but "name<TAB>count" is
// skipped.
void ParseReasonFields(std::string_view fields, Stats* stats) {
  const std::vector<std::string> name_and_count = util::Split(fields, '\t');
  if (name_and_count.size() != 2 || name_and_count[0].empty()) return;
  if (const std::optional<uint64_t> count = ParseCount(name_and_count[1])) {
    stats->reasons[name_and_count[0]] += *count;
  }
}

constexpr size_t kLabelWidth = 20;

std::string PadRight(std::string_view text, size_t width) {
  std::string out(text);
  if (out.size() < width) out.append(width - out.size(), ' ');
  return out;
}

uint64_t SumReasons(const Stats& stats, Outcome outcome) {
  uint64_t sum = 0;
  for (const ReasonInfo& info : kReasons) {
    if (info.outcome == outcome) sum += stats.GetReason(info.reason);
  }
  return sum;
}

// The outcome's non-zero reasons, largest first, indented under its row.
std::string FormatReasons(const Stats& stats, Outcome outcome) {
  std::vector<std::pair<uint64_t, std::string_view>> rows;
  for (const ReasonInfo& info : kReasons) {
    if (info.outcome != outcome) continue;
    if (const uint64_t count = stats.GetReason(info.reason)) rows.emplace_back(count, info.name);
  }
  std::sort(rows.begin(), rows.end(), [](const auto& a, const auto& b) {
    return a.first != b.first ? a.first > b.first : a.second < b.second;
  });
  std::string out;
  for (const auto& [count, name] : rows) {
    out += "  " + PadRight(name, kLabelWidth) + std::to_string(count) + "\n";
  }
  return out;
}

// Runs `mutate` on the counters while holding an exclusive lock on the file.
bool WithLockedStats(const std::string& cache_dir,
                     const std::function<void(Stats*)>& mutate) {
  if (!util::MakeDirs(cache_dir)) return false;
  const std::string path = StatsPath(cache_dir);

  int fd = ::open(path.c_str(), O_RDWR | O_CREAT, 0644);
  if (fd < 0) return false;
  if (::flock(fd, LOCK_EX) != 0) {
    ::close(fd);
    return false;
  }

  std::string contents;
  char buf[4096];
  ssize_t n;
  while ((n = ::read(fd, buf, sizeof(buf))) > 0) contents.append(buf, static_cast<size_t>(n));

  Stats stats = ParseStats(contents);
  mutate(&stats);
  const std::string rendered = RenderStats(stats);

  bool ok = ::lseek(fd, 0, SEEK_SET) == 0 && ::ftruncate(fd, 0) == 0;
  if (ok) {
    size_t written = 0;
    while (written < rendered.size()) {
      ssize_t w = ::write(fd, rendered.data() + written, rendered.size() - written);
      if (w <= 0) { ok = false; break; }
      written += static_cast<size_t>(w);
    }
  }
  ::flock(fd, LOCK_UN);
  ::close(fd);
  return ok;
}

}  // namespace

uint64_t Stats::GetReason(Reason reason) const {
  auto it = reasons.find(GetReasonInfo(reason).name);
  return it == reasons.end() ? 0 : it->second;
}

void Stats::AddReason(Reason reason, uint64_t n) {
  const ReasonInfo& info = GetReasonInfo(reason);
  if (std::optional<Counter> counter = CounterFor(info.outcome)) Add(*counter, n);
  auto it = reasons.find(info.name);
  if (it == reasons.end()) it = reasons.emplace(std::string(info.name), 0).first;
  it->second += n;
}

// Positional counters first, which is all an older version reads. Anything
// after them that is not a well-formed reason line is ignored.
Stats ParseStats(const std::string& text) {
  Stats stats;
  size_t index = 0;
  for (const std::string& line : util::Split(text, '\n')) {
    if (util::StartsWith(line, kReasonLinePrefix)) {
      ParseReasonFields(std::string_view(line).substr(kReasonLinePrefix.size()), &stats);
      continue;
    }
    if (index >= static_cast<size_t>(Counter::kCount)) continue;
    const std::string trimmed = util::TrimWhitespace(line);
    if (trimmed.empty()) continue;
    stats.values[index++] = std::strtoull(trimmed.c_str(), nullptr, 10);
  }
  return stats;
}

std::string RenderStats(const Stats& stats) {
  std::string out;
  for (size_t i = 0; i < static_cast<size_t>(Counter::kCount); ++i) {
    out += std::to_string(stats.values[i]);
    out.push_back('\n');
  }
  for (const auto& [name, count] : stats.reasons) {
    if (count == 0) continue;
    out += std::string(kReasonLinePrefix) + name + "\t" + std::to_string(count) + "\n";
  }
  return out;
}

void RecordCounter(const std::string& cache_dir, Counter counter) {
  WithLockedStats(cache_dir, [counter](Stats* stats) { stats->Add(counter); });
}

void RecordCounters(const std::string& cache_dir, Counter first, Counter second) {
  WithLockedStats(cache_dir, [first, second](Stats* stats) {
    stats->Add(first);
    stats->Add(second);
  });
}

void RecordDecision(const std::string& cache_dir, const Decision& decision) {
  VCACHE_LOG(std::string(OutcomeName(GetReasonInfo(decision.reason).outcome)) +
             ": " + decision.Describe());
  WithLockedStats(cache_dir, [&decision](Stats* stats) {
    stats->AddReason(decision.reason);
  });
}

Stats ReadStats(const std::string& cache_dir) {
  auto text = util::ReadFile(StatsPath(cache_dir));
  if (!text) return Stats{};
  return ParseStats(*text);
}

bool ZeroStats(const std::string& cache_dir) {
  return WithLockedStats(cache_dir, [](Stats* stats) { *stats = Stats{}; });
}

std::string FormatStats(const Stats& stats, const std::string& cache_dir,
                        uint64_t cache_bytes, uint64_t max_bytes) {
  const uint64_t hits =
      stats.Get(Counter::kHitDisk) + stats.Get(Counter::kHitS3);
  const uint64_t misses = stats.Get(Counter::kMiss);
  const uint64_t lookups = hits + misses;

  std::ostringstream out;
  out << "cache directory     " << cache_dir << "\n";
  const auto print_counter = [&](size_t i) {
    out.width(20);
    out.setf(std::ios::left);
    out << kNames[i];
    out.unsetf(std::ios::left);
    out << stats.values[i] << "\n";
  };
  for (size_t i = 0; i < static_cast<size_t>(Counter::kCount); ++i) {
    // Stored last for older readers, shown beside the hits they are a part of.
    if (i == static_cast<size_t>(Counter::kManifestHit) ||
        i == static_cast<size_t>(Counter::kManifestRecordedOnPreprocessorHit)) {
      continue;
    }
    print_counter(i);
    if (i == static_cast<size_t>(Counter::kHitS3)) {
      print_counter(static_cast<size_t>(Counter::kManifestHit));
      print_counter(static_cast<size_t>(Counter::kManifestRecordedOnPreprocessorHit));
    } else if (i == static_cast<size_t>(Counter::kUncacheable)) {
      out << FormatReasons(stats, Outcome::kUncacheable);
      // Passthrough has no counter of its own, so it appears only once a
      // reason has been recorded.
      if (const uint64_t passthrough = SumReasons(stats, Outcome::kPassthrough)) {
        out << PadRight(OutcomeName(Outcome::kPassthrough), kLabelWidth) << passthrough
            << "\n" << FormatReasons(stats, Outcome::kPassthrough);
      }
    } else if (i == static_cast<size_t>(Counter::kPreprocessFailed)) {
      out << FormatReasons(stats, Outcome::kPreprocessFailed);
    }
  }
  out.width(20);
  out.setf(std::ios::left);
  out << "hit rate";
  out.unsetf(std::ios::left);
  if (lookups == 0) {
    out << "n/a\n";
  } else {
    char buf[32];
    std::snprintf(buf, sizeof(buf), "%.2f%%",
                  100.0 * static_cast<double>(hits) / static_cast<double>(lookups));
    out << buf << "\n";
  }

  auto human = [](uint64_t bytes) {
    static const char* kUnits[] = {"B", "KiB", "MiB", "GiB", "TiB"};
    double v = static_cast<double>(bytes);
    int unit = 0;
    while (v >= 1024.0 && unit < 4) { v /= 1024.0; ++unit; }
    char buf[48];
    std::snprintf(buf, sizeof(buf), "%.2f %s", v, kUnits[unit]);
    return std::string(buf);
  };
  out.width(20);
  out.setf(std::ios::left);
  out << "cache size";
  out.unsetf(std::ios::left);
  out << human(cache_bytes) << " / " << human(max_bytes) << "\n";
  return out.str();
}

std::string FormatStatsJson(const Stats& stats, uint64_t cache_bytes, uint64_t max_bytes) {
  // Keep script-facing names independent of changes to the display labels.
  static constexpr const char* fields[] = {
      "hit_disk", "hit_s3", "miss", "uncacheable", "compile_failed",
      "entries_stored", "store_failed", "preprocess_failed", "cache_media_errors",
      "manifest_hits", "pp_hits_recorded",
  };
  static_assert(std::size(fields) == static_cast<size_t>(Counter::kCount));

  std::ostringstream out;
  out.imbue(std::locale::classic());
  out << "{\"counters\":{";
  for (size_t i = 0; i < std::size(fields); ++i) {
    out << std::quoted(fields[i]) << ':' << stats.values[i] << ',';
  }
  out << "\"passthrough\":" << SumReasons(stats, Outcome::kPassthrough)
      << "},\"reasons\":{";
  // As in the text report, only emit labels from this build's reason table.
  const char* separator = "";
  for (const ReasonInfo& info : kReasons) {
    if (const uint64_t count = stats.GetReason(info.reason)) {
      out << separator << std::quoted(info.name) << ':' << count;
      separator = ",";
    }
  }
  out << "},\"cache_bytes\":" << cache_bytes << ",\"max_bytes\":" << max_bytes
      << ",\"hit_rate_percent\":";
  const double hits = static_cast<double>(stats.Get(Counter::kHitDisk)) +
                      static_cast<double>(stats.Get(Counter::kHitS3));
  const double lookups = hits + static_cast<double>(stats.Get(Counter::kMiss));
  if (lookups == 0) {
    out << "null";
  } else {
    out << std::fixed << std::setprecision(2) << 100.0 * hits / lookups;
  }
  out << "}\n";
  return out.str();
}

}  // namespace vcache::core
