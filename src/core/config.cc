// SPDX-FileCopyrightText: 2026 Unto Labs
// SPDX-License-Identifier: Apache-2.0
#include "core/config.h"

#include <climits>
#include <cerrno>
#include <cstdlib>
#include <sstream>

#include "util/fs.h"
#include "util/log.h"
#include "util/str.h"

#define TOML_EXCEPTIONS 0
#include "toml.hpp"

namespace vcache::core {
namespace {

std::optional<std::string> Env(const char* name) {
  const char* v = std::getenv(name);
  if (v == nullptr || *v == '\0') return std::nullopt;
  return std::string(v);
}

bool EnvBool(const char* name, bool fallback) {
  auto v = Env(name);
  if (!v) return fallback;
  const std::string lower = util::AsciiLower(*v);
  if (lower == "1" || lower == "true" || lower == "yes" || lower == "on") return true;
  if (lower == "0" || lower == "false" || lower == "no" || lower == "off") return false;
  return fallback;
}

std::string DefaultDiskDir() {
  if (auto v = Env("XDG_CACHE_HOME")) return *v + "/vcache";
  if (auto home = Env("HOME")) return *home + "/.cache/vcache";
  return "/tmp/vcache";
}

std::string FindConfigFile() {
  if (auto v = Env("VCACHE_CONFIG")) return *v;
  if (auto v = Env("XDG_CONFIG_HOME")) {
    std::string p = *v + "/vcache/config.toml";
    if (util::FileExists(p)) return p;
  }
  if (auto home = Env("HOME")) {
    std::string p = *home + "/.config/vcache/config.toml";
    if (util::FileExists(p)) return p;
  }
  if (util::FileExists("/etc/vcache/config.toml")) return "/etc/vcache/config.toml";
  return "";
}

// toml++ node accessors that tolerate a missing or wrongly typed key.
std::optional<std::string> TomlString(const toml::table& t, std::string_view key) {
  if (auto node = t[key].as_string()) return std::string(node->get());
  return std::nullopt;
}

std::optional<bool> TomlBool(const toml::table& t, std::string_view key) {
  if (auto node = t[key].as_boolean()) return node->get();
  return std::nullopt;
}

std::optional<int64_t> TomlInt(const toml::table& t, std::string_view key) {
  if (auto node = t[key].as_integer()) return node->get();
  return std::nullopt;
}

std::vector<std::string> TomlStringArray(const toml::table& t, std::string_view key,
                                         std::vector<std::string>* warnings) {
  std::vector<std::string> out;
  auto arr = t[key].as_array();
  if (arr == nullptr) return out;
  for (const auto& element : *arr) {
    if (auto s = element.as_string()) {
      out.push_back(std::string(s->get()));
    } else if (warnings != nullptr) {
      warnings->push_back(std::string(key) + ": ignoring non-string array entry");
    }
  }
  return out;
}

void ApplyTomlFile(const std::string& path, Config* config) {
  auto text = util::ReadFile(path);
  if (!text) {
    config->warnings.push_back("could not read config file " + path);
    return;
  }
  toml::parse_result parsed = toml::parse(*text, path);
  if (!parsed) {
    std::ostringstream oss;
    oss << "config parse error at " << path << ":"
        << parsed.error().source().begin.line << ": "
        << parsed.error().description();
    config->warnings.push_back(oss.str());
    return;
  }
  config->loaded_from = path;
  const toml::table& root = parsed.table();

  if (auto disk = root["cache"]["disk"].as_table()) {
    if (auto v = TomlBool(*disk, "enabled")) config->disk.enabled = *v;
    if (auto v = TomlString(*disk, "dir")) config->disk.dir = util::ExpandTilde(*v);
    if (auto v = TomlString(*disk, "size")) {
      uint64_t bytes = 0;
      if (util::ParseSize(*v, &bytes)) {
        config->disk.max_size = bytes;
      } else {
        config->warnings.push_back("cache.disk.size: unparseable size '" + *v + "'");
      }
    } else if (auto n = TomlInt(*disk, "size")) {
      if (*n > 0) config->disk.max_size = static_cast<uint64_t>(*n);
    }
  }

  if (auto s3 = root["cache"]["s3"].as_table()) {
    // Presence of a bucket is what turns the S3 layer on.
    if (auto v = TomlString(*s3, "bucket")) {
      config->s3.bucket = *v;
      config->s3.enabled = true;
    }
    if (auto v = TomlBool(*s3, "enabled")) config->s3.enabled = *v;
    if (auto v = TomlString(*s3, "region")) config->s3.region = *v;
    if (auto v = TomlString(*s3, "prefix")) config->s3.prefix = *v;
    if (auto v = TomlString(*s3, "endpoint")) config->s3.endpoint = *v;
    if (auto v = TomlBool(*s3, "path_style")) config->s3.use_path_style = *v;
    if (auto v = TomlBool(*s3, "no_credentials")) config->s3.no_credentials = *v;
    if (auto v = TomlInt(*s3, "timeout")) {
      if (*v > 0) config->s3.timeout_seconds = static_cast<int>(*v);
    }
    if (auto v = TomlBool(*s3, "assume_no_list_bucket")) {
      config->s3.assume_no_list_bucket = *v;
    }
    if (auto v = TomlInt(*s3, "ttl_days")) {
      if (*v >= 0) config->s3.ttl_days = static_cast<int>(*v);
    }
    if (auto v = TomlInt(*s3, "refresh_days")) {
      if (*v >= 0) config->s3.refresh_days = static_cast<int>(*v);
    }
    if (auto v = TomlString(*s3, "size")) {
      uint64_t bytes = 0;
      if (util::ParseSize(*v, &bytes)) {
        config->s3.max_size = bytes;
      } else {
        config->warnings.push_back("cache.s3.size: unparseable size '" + *v + "'");
      }
    } else if (auto n = TomlInt(*s3, "size")) {
      if (*n >= 0) config->s3.max_size = static_cast<uint64_t>(*n);
    }
  }

  if (auto d = root["daemon"].as_table()) {
    if (auto v = TomlBool(*d, "single_flight")) config->daemon.single_flight = *v;
    if (auto v = TomlBool(*d, "admission")) config->daemon.admission = *v;
    if (auto v = TomlInt(*d, "default_compile_kb")) {
      if (*v > 0) config->daemon.default_compile_kb = static_cast<uint64_t>(*v);
    }
    if (auto v = TomlInt(*d, "default_link_kb")) {
      if (*v > 0) config->daemon.default_link_kb = static_cast<uint64_t>(*v);
    }
    if (auto v = TomlInt(*d, "jobserver_min_jobs")) {
      if (*v > 0) {
        config->daemon.jobserver_min_jobs = static_cast<uint64_t>(*v);
      } else {
        config->warnings.push_back("daemon.jobserver_min_jobs: " + std::to_string(*v) +
            " is not a positive job count; keeping " +
            std::to_string(config->daemon.jobserver_min_jobs));
      }
    } else if (d->contains("jobserver_min_jobs")) {
      config->warnings.push_back(
          "daemon.jobserver_min_jobs: expected a positive job count; keeping " +
          std::to_string(config->daemon.jobserver_min_jobs));
    }
    if (auto v = TomlString(*d, "mode")) {
      if (!ParseDaemonMode(*v, &config->daemon.mode)) {
        config->warnings.push_back("daemon.mode: unknown mode '" + *v +
                                   "' (expected off, on or auto)");
      }
    }
    if (auto v = TomlInt(*d, "idle_timeout")) {
      if (*v >= 0) config->daemon.idle_timeout_seconds = static_cast<int>(*v);
    }
    if (auto v = TomlInt(*d, "upload_threads")) {
      if (*v > 0) config->daemon.upload_threads = static_cast<int>(*v);
    }
    if (auto v = TomlString(*d, "socket")) {
      config->daemon.socket = util::ExpandTilde(*v);
    }
    if (auto v = TomlBool(*d, "jobserver")) config->daemon.jobserver = *v;
    if (auto v = TomlInt(*d, "jobserver_jobs")) {
      if (*v > 0 && *v <= static_cast<int64_t>(INT_MAX)) {
        config->daemon.jobserver_jobs = static_cast<int>(*v);
      } else {
        config->warnings.push_back(
            "daemon.jobserver_jobs: " + std::to_string(*v) +
            " is not a pool size; using online CPUs");
        config->daemon.jobserver_jobs = 0;
      }
    }
  }

  if (auto vc = root["vcache"].as_table()) {
    for (std::string& spec : TomlStringArray(*vc, "roots", &config->warnings)) {
      config->root_specs.push_back(std::move(spec));
    }
    if (auto v = TomlBool(*vc, "map_cwd")) config->map_cwd = *v;
    if (auto v = TomlString(*vc, "cwd_name")) config->cwd_canonical_name = *v;
    if (auto v = TomlBool(*vc, "read_only")) config->read_only = *v;
    if (auto v = TomlBool(*vc, "error_on_cache_media_failure")) {
      config->error_on_cache_media_failure = *v;
    }
    for (std::string& name :
         TomlStringArray(*vc, "hash_env_vars", &config->warnings)) {
      config->extra_env_vars.push_back(std::move(name));
    }
    for (std::string& name :
         TomlStringArray(*vc, "rust_path_env_vars", &config->warnings)) {
      config->rust_path_env_vars.push_back(std::move(name));
    }
    if (auto v = TomlString(*vc, "incoming_prefix_maps")) {
      if (!ParseIncomingMapPolicy(*v, &config->incoming_map_policy)) {
        config->warnings.push_back(
            "vcache.incoming_prefix_maps: unknown policy '" + *v +
            "' (expected error, strip or keep)");
      }
    }
    if (auto v = TomlString(*vc, "native_target")) {
      if (!ParseNativeTargetPolicy(*v, &config->native_target_policy)) {
        config->warnings.push_back("vcache.native_target: unknown policy '" + *v +
                                   "' (expected resolve or uncacheable)");
      }
    }
    if (auto v = TomlString(*vc, "dep_scan")) {
      if (!ParseDepScanPolicy(*v, &config->dep_scan_policy)) {
        config->warnings.push_back("vcache.dep_scan: unknown policy '" + *v +
                                   "' (expected manifest or uncacheable)");
      }
    }
    if (auto v = TomlBool(*vc, "cxx_manifest")) config->cxx_manifest = *v;
    if (auto v = TomlBool(*vc, "cxx_manifest_trace")) config->cxx_manifest_trace = *v;
    if (auto v = TomlBool(*vc, "cxx_manifest_absent_deps")) {
      config->cxx_manifest_absent_deps = *v;
    }
    if (auto v = TomlString(*vc, "rust_dep_info")) {
      if (!ParseRustDepInfoPolicy(*v, &config->rust_dep_info_policy)) {
        config->warnings.push_back("vcache.rust_dep_info: unknown policy '" + *v +
                                   "' (expected manifest or always)");
      }
    }
  }
}

void ApplyEnvironment(Config* config) {
  if (auto v = Env("VCACHE_DIR")) config->disk.dir = util::ExpandTilde(*v);
  if (auto v = Env("VCACHE_CACHE_SIZE")) {
    uint64_t bytes = 0;
    if (util::ParseSize(*v, &bytes)) {
      config->disk.max_size = bytes;
    } else {
      config->warnings.push_back("VCACHE_CACHE_SIZE: unparseable size '" + *v + "'");
    }
  }
  config->disk.enabled = EnvBool("VCACHE_DISK", config->disk.enabled);

  if (auto v = Env("VCACHE_S3_BUCKET")) {
    config->s3.bucket = *v;
    config->s3.enabled = true;
  }
  if (auto v = Env("VCACHE_S3_REGION")) config->s3.region = *v;
  if (auto v = Env("VCACHE_S3_PREFIX")) config->s3.prefix = *v;
  if (auto v = Env("VCACHE_S3_ENDPOINT")) config->s3.endpoint = *v;
  config->s3.use_path_style = EnvBool("VCACHE_S3_PATH_STYLE", config->s3.use_path_style);
  config->s3.no_credentials =
      EnvBool("VCACHE_S3_NO_CREDENTIALS", config->s3.no_credentials);
  if (auto v = Env("VCACHE_S3_TTL_DAYS")) {
    char* end = nullptr;
    const long days = std::strtol(v->c_str(), &end, 10);
    if (end != v->c_str() && *end == '\0' && days >= 0) {
      config->s3.ttl_days = static_cast<int>(days);
    } else {
      config->warnings.push_back("VCACHE_S3_TTL_DAYS: not a day count '" + *v + "'");
    }
  }
  if (auto v = Env("VCACHE_S3_REFRESH_DAYS")) {
    char* end = nullptr;
    const long days = std::strtol(v->c_str(), &end, 10);
    if (end != v->c_str() && *end == '\0' && days >= 0) {
      config->s3.refresh_days = static_cast<int>(days);
    } else {
      config->warnings.push_back("VCACHE_S3_REFRESH_DAYS: not a day count '" + *v + "'");
    }
  }
  if (config->s3.ttl_days > 0 && config->s3.refresh_days >= config->s3.ttl_days) {
    config->warnings.push_back(
        "cache.s3.refresh_days (" + std::to_string(config->s3.refresh_days) +
        ") is not below ttl_days (" + std::to_string(config->s3.ttl_days) +
        "): entries expire before they are refreshed");
  }
  if (auto v = Env("VCACHE_S3_CACHE_SIZE")) {
    uint64_t bytes = 0;
    if (util::ParseSize(*v, &bytes)) {
      config->s3.max_size = bytes;
    } else {
      config->warnings.push_back("VCACHE_S3_CACHE_SIZE: unparseable size '" + *v + "'");
    }
  }

  // Standard AWS variables, so existing credential setups work unchanged.
  if (auto v = Env("AWS_ACCESS_KEY_ID")) config->s3.access_key = *v;
  if (auto v = Env("AWS_SECRET_ACCESS_KEY")) config->s3.secret_key = *v;
  if (auto v = Env("AWS_SESSION_TOKEN")) config->s3.session_token = *v;
  if (auto v = Env("AWS_DEFAULT_REGION")) config->s3.region = *v;
  if (auto v = Env("AWS_REGION")) config->s3.region = *v;

  // VCACHE_ROOTS is colon-separated, like PATH. Entries may carry an "=TARGET".
  if (auto v = Env("VCACHE_ROOTS")) {
    for (std::string& spec : util::Split(*v, ':', /*skip_empty=*/true)) {
      config->root_specs.push_back(std::move(spec));
    }
  }
  config->map_cwd = EnvBool("VCACHE_MAP_CWD", config->map_cwd);
  if (auto v = Env("VCACHE_CWD_NAME")) config->cwd_canonical_name = *v;

  if (auto v = Env("VCACHE_HASH_ENV_VARS")) {
    for (std::string& name : util::Split(*v, ',', /*skip_empty=*/true)) {
      config->extra_env_vars.push_back(util::TrimWhitespace(name));
    }
  }
  if (auto v = Env("VCACHE_RUST_PATH_ENV_VARS")) {
    for (std::string& name : util::Split(*v, ',', /*skip_empty=*/true)) {
      config->rust_path_env_vars.push_back(util::TrimWhitespace(name));
    }
  }

  config->disabled = EnvBool("VCACHE_DISABLE", config->disabled);
  config->read_only = EnvBool("VCACHE_READONLY", config->read_only);
  config->error_on_cache_media_failure =
      EnvBool("VCACHE_ERROR_ON_CACHE_MEDIA_FAILURE",
              config->error_on_cache_media_failure);
  config->recache = EnvBool("VCACHE_RECACHE", config->recache);
  config->link_cache = EnvBool("VCACHE_LINK_CACHE", config->link_cache);

  if (auto v = Env("VCACHE_INCOMING_PREFIX_MAPS")) {
    if (!ParseIncomingMapPolicy(*v, &config->incoming_map_policy)) {
      config->warnings.push_back(
          "VCACHE_INCOMING_PREFIX_MAPS: unknown policy '" + *v +
          "' (expected error, strip or keep)");
    }
  }

  if (auto v = Env("VCACHE_NATIVE_TARGET")) {
    if (!ParseNativeTargetPolicy(*v, &config->native_target_policy)) {
      config->warnings.push_back("VCACHE_NATIVE_TARGET: unknown policy '" + *v +
                                 "' (expected resolve or uncacheable)");
    }
  }

  if (auto v = Env("VCACHE_DAEMON")) {
    if (!ParseDaemonMode(*v, &config->daemon.mode)) {
      config->warnings.push_back("VCACHE_DAEMON: unknown mode '" + *v +
                                 "' (expected off, on or auto)");
    }
  }
  if (auto v = Env("VCACHE_DAEMON_IDLE_TIMEOUT")) {
    char* end = nullptr;
    const long n = std::strtol(v->c_str(), &end, 10);
    if (end != v->c_str() && *end == '\0' && n >= 0) {
      config->daemon.idle_timeout_seconds = static_cast<int>(n);
    } else {
      config->warnings.push_back("VCACHE_DAEMON_IDLE_TIMEOUT: expected seconds, got '" +
                                 *v + "'");
    }
  }
  if (auto v = Env("VCACHE_DAEMON_UPLOAD_THREADS")) {
    char* end = nullptr;
    const long n = std::strtol(v->c_str(), &end, 10);
    if (end != v->c_str() && *end == '\0' && n > 0 && n <= 256) {
      config->daemon.upload_threads = static_cast<int>(n);
    } else {
      config->warnings.push_back("VCACHE_DAEMON_UPLOAD_THREADS: expected 1-256, got '" +
                                 *v + "'");
    }
  }
  if (auto v = Env("VCACHE_DAEMON_SOCKET")) {
    config->daemon.socket = util::ExpandTilde(*v);
  }
  config->daemon.single_flight =
      EnvBool("VCACHE_DAEMON_SINGLE_FLIGHT", config->daemon.single_flight);
  config->daemon.admission = EnvBool("VCACHE_DAEMON_ADMISSION", config->daemon.admission);
  for (const auto& [name, destination] : {
      std::pair{"VCACHE_DAEMON_DEFAULT_COMPILE_KB", &config->daemon.default_compile_kb},
      std::pair{"VCACHE_DAEMON_DEFAULT_LINK_KB", &config->daemon.default_link_kb},
      std::pair{"VCACHE_DAEMON_JOBSERVER_MIN_JOBS", &config->daemon.jobserver_min_jobs}}) {
    if (auto value = Env(name)) {
      char* end = nullptr;
      errno = 0;
      const unsigned long long parsed = std::strtoull(value->c_str(), &end, 10);
      // strtoull skips leading whitespace before accepting a minus sign.
      if (value->find('-') == std::string::npos && end != value->c_str() &&
          *end == '\0' && parsed > 0 && errno != ERANGE) {
        *destination = parsed;
      } else if (destination == &config->daemon.jobserver_min_jobs) {
        config->warnings.push_back(std::string(name) + ": expected a positive job count, got '" +
            *value + "'; keeping " + std::to_string(*destination));
      }
    }
  }
  config->daemon.jobserver = EnvBool("VCACHE_DAEMON_JOBSERVER", config->daemon.jobserver);
  if (auto v = Env("VCACHE_DAEMON_JOBSERVER_JOBS")) {
    char* end = nullptr;
    const long n = std::strtol(v->c_str(), &end, 10);
    if (end == v->c_str() || *end != '\0') {
      config->warnings.push_back(
          "VCACHE_DAEMON_JOBSERVER_JOBS: expected a job count, got '" + *v + "'");
    } else if (n <= 0 || n > INT_MAX) {
      config->warnings.push_back(
          "VCACHE_DAEMON_JOBSERVER_JOBS: " + *v +
          " is not a pool size; using online CPUs");
      config->daemon.jobserver_jobs = 0;
    } else {
      config->daemon.jobserver_jobs = static_cast<int>(n);
    }
  }

  if (auto v = Env("VCACHE_DEP_SCAN")) {
    if (!ParseDepScanPolicy(*v, &config->dep_scan_policy)) {
      config->warnings.push_back("VCACHE_DEP_SCAN: unknown policy '" + *v +
                                 "' (expected manifest or uncacheable)");
    }
  }

  config->cxx_manifest = EnvBool("VCACHE_CXX_MANIFEST", config->cxx_manifest);
  config->cxx_manifest_trace =
      EnvBool("VCACHE_CXX_MANIFEST_TRACE", config->cxx_manifest_trace);
  config->cxx_manifest_absent_deps =
      EnvBool("VCACHE_CXX_MANIFEST_ABSENT_DEPS", config->cxx_manifest_absent_deps);

  if (auto v = Env("VCACHE_RUST_DEP_INFO")) {
    if (!ParseRustDepInfoPolicy(*v, &config->rust_dep_info_policy)) {
      config->warnings.push_back("VCACHE_RUST_DEP_INFO: unknown policy '" + *v +
                                 "' (expected manifest or always)");
    }
  }
}

}  // namespace

bool ParseNativeTargetPolicy(std::string_view name, NativeTargetPolicy* out) {
  if (name == "resolve") {
    *out = NativeTargetPolicy::kResolve;
    return true;
  }
  if (name == "uncacheable") {
    *out = NativeTargetPolicy::kUncacheable;
    return true;
  }
  return false;
}

const char* NativeTargetPolicyName(NativeTargetPolicy policy) {
  switch (policy) {
    case NativeTargetPolicy::kResolve: return "resolve";
    case NativeTargetPolicy::kUncacheable: return "uncacheable";
  }
  return "resolve";
}

bool ParseDepScanPolicy(std::string_view name, DepScanPolicy* out) {
  if (name == "manifest") {
    *out = DepScanPolicy::kManifest;
    return true;
  }
  if (name == "uncacheable" || name == "off") {
    *out = DepScanPolicy::kUncacheable;
    return true;
  }
  return false;
}

const char* DepScanPolicyName(DepScanPolicy policy) {
  switch (policy) {
    case DepScanPolicy::kManifest: return "manifest";
    case DepScanPolicy::kUncacheable: return "uncacheable";
  }
  return "manifest";
}

bool ParseRustDepInfoPolicy(std::string_view name, RustDepInfoPolicy* out) {
  if (name == "manifest") {
    *out = RustDepInfoPolicy::kManifest;
    return true;
  }
  if (name == "always") {
    *out = RustDepInfoPolicy::kAlways;
    return true;
  }
  return false;
}

bool ParseDaemonMode(std::string_view name, DaemonMode* out) {
  if (name == "off" || name == "0" || name == "false") {
    *out = DaemonMode::kOff;
    return true;
  }
  if (name == "on" || name == "1" || name == "true") {
    *out = DaemonMode::kOn;
    return true;
  }
  if (name == "auto") {
    *out = DaemonMode::kAuto;
    return true;
  }
  return false;
}

const char* RustDepInfoPolicyName(RustDepInfoPolicy policy) {
  switch (policy) {
    case RustDepInfoPolicy::kManifest: return "manifest";
    case RustDepInfoPolicy::kAlways: return "always";
  }
  return "manifest";
}

const char* DaemonModeName(DaemonMode mode) {
  switch (mode) {
    case DaemonMode::kOff: return "off";
    case DaemonMode::kOn: return "on";
    case DaemonMode::kAuto: return "auto";
  }
  return "off";
}

Config LoadConfig() {
  Config config;
  config.disk.dir = DefaultDiskDir();

  const std::string path = FindConfigFile();
  if (!path.empty()) ApplyTomlFile(path, &config);
  ApplyEnvironment(&config);

  if (config.disk.dir.empty()) config.disk.dir = DefaultDiskDir();
  if (config.s3.enabled && config.s3.bucket.empty()) {
    config.warnings.push_back("s3 cache enabled but no bucket configured; disabling");
    config.s3.enabled = false;
  }
  if (config.s3.enabled && !config.s3.no_credentials &&
      (config.s3.access_key.empty() || config.s3.secret_key.empty())) {
    config.warnings.push_back(
        "s3 cache enabled but AWS credentials are not set; disabling");
    config.s3.enabled = false;
  }
  return config;
}

std::string DescribeConfig(const Config& config) {
  std::ostringstream out;
  out << "config file:      " << (config.loaded_from.empty() ? "(none)" : config.loaded_from) << "\n";
  out << "disk cache:       " << (config.disk.enabled ? "enabled" : "disabled") << "\n";
  out << "  dir:            " << config.disk.dir << "\n";
  out << "  max size:       " << config.disk.max_size << " bytes\n";
  out << "s3 cache:         " << (config.s3.enabled ? "enabled" : "disabled") << "\n";
  if (config.s3.enabled) {
    out << "  bucket:         " << config.s3.bucket << "\n";
    out << "  region:         " << config.s3.region << "\n";
    out << "  prefix:         " << config.s3.prefix << "\n";
    if (!config.s3.endpoint.empty()) out << "  endpoint:       " << config.s3.endpoint << "\n";
    out << "  path style:     " << (config.s3.use_path_style ? "yes" : "no") << "\n";
    out << "  credentials:    "
        << (config.s3.no_credentials ? "anonymous" : "from environment") << "\n";
    out << "  ttl:            ";
    if (config.s3.ttl_days > 0) {
      out << config.s3.ttl_days << " days\n";
    } else {
      out << "none\n";
    }
    out << "  refresh:        ";
    if (config.s3.RefreshDays() > 0) {
      out << "entries at least " << config.s3.RefreshDays() << " days old, on a hit\n";
    } else {
      out << "never\n";
    }
    out << "  max size:       ";
    if (config.s3.max_size > 0) {
      out << config.s3.max_size << " bytes (enforced by --trim)\n";
    } else {
      out << "uncapped\n";
    }
  }
  out << "daemon:           " << DaemonModeName(config.daemon.mode) << "\n";
  if (config.daemon.mode != DaemonMode::kOff) {
    out << "  single flight:  " << (config.daemon.single_flight ? "on" : "off") << "\n";
    out << "  admission:      " << (config.daemon.admission ? "on" : "off") << "\n";
    out << "  compile kB:     " << config.daemon.default_compile_kb << "\n";
    out << "  link kB:        " << config.daemon.default_link_kb << "\n";
    out << "  idle timeout:   ";
    if (config.daemon.idle_timeout_seconds > 0) {
      out << config.daemon.idle_timeout_seconds << " s\n";
    } else {
      out << "none\n";
    }
    out << "  upload threads: " << config.daemon.upload_threads << "\n";
    if (!config.daemon.socket.empty()) {
      out << "  socket:         " << config.daemon.socket << "\n";
    }
    out << "  jobserver:      " << (config.daemon.jobserver ? "on" : "off") << "\n";
    if (config.daemon.jobserver) {
      out << "  jobserver jobs: "
          << (config.daemon.jobserver_jobs > 0 ? std::to_string(config.daemon.jobserver_jobs)
                                               : "online CPUs")
          << "\n";
      out << "  jobserver min:  " << config.daemon.jobserver_min_jobs << "\n";
    }
  }
  out << "roots:            "
      << (config.root_specs.empty() ? "(none)" : util::Join(config.root_specs, ", ")) << "\n";
  out << "map cwd:          " << (config.map_cwd ? "yes" : "no") << "\n";
  out << "incoming maps:    " << IncomingMapPolicyName(config.incoming_map_policy)
      << "\n";
  out << "native target:    " << NativeTargetPolicyName(config.native_target_policy)
      << "\n";
  out << "dependency scans: " << DepScanPolicyName(config.dep_scan_policy) << "\n";
  out << "rust dep-info:    " << RustDepInfoPolicyName(config.rust_dep_info_policy)
      << "\n";
  out << "c/c++ manifest:   " << (config.cxx_manifest ? "on" : "off") << "\n";
  out << "c/c++ manifest trace: " << (config.cxx_manifest_trace ? "on" : "off") << "\n";
  out << "c/c++ manifest absent-deps lists: "
      << (config.cxx_manifest_absent_deps ? "on" : "off") << "\n";
  out << "read only:        " << (config.read_only ? "yes" : "no") << "\n";
  out << "error on media failure: "
      << (config.error_on_cache_media_failure ? "yes" : "no") << "\n";
  out << "disabled:         " << (config.disabled ? "yes" : "no") << "\n";
  if (!config.extra_env_vars.empty()) {
    out << "hashed env vars:  " << util::Join(config.extra_env_vars, ", ") << "\n";
  }
  if (!config.rust_path_env_vars.empty()) {
    out << "rust path env:    " << util::Join(config.rust_path_env_vars, ", ") << "\n";
  }
  for (const std::string& w : config.warnings) out << "warning: " << w << "\n";
  return out.str();
}

}  // namespace vcache::core
