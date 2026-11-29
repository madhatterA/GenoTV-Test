// Session-wide libtorrent disk backend: torrents whose info-hash is registered
// as "RAM" are stored in memory only (zero bytes written to disk); every other
// torrent is served unchanged by libtorrent's own default disk backend.
#ifndef TRANSPORT_HYBRID_DISK_IO_HPP_
#define TRANSPORT_HYBRID_DISK_IO_HPP_
#include <cstdint>
#include <memory>
#include <mutex>
#include <string>
#include <unordered_map>
#include <vector>
#include <libtorrent/session_params.hpp>

namespace transport_lt {

struct RamStore;

// Lowercase hex of a 20-byte hash; the registry key.
std::string hex_of_hash(libtorrent::sha1_hash const& h);

// Info-hash (lowercase hex of storage_params.info_hash, i.e. the torrent's
// info_hash_t::get_best()) -> in-memory store. Shared by the disk backend
// (libtorrent network thread) and the C API (Dart-call thread).
class RamRegistry {
 public:
  void reg(const std::string& hex, int64_t ring_bytes);
  void release(const std::string& hex);
  bool registered(const std::string& hex) const;
  std::shared_ptr<RamStore> find(const std::string& hex) const;
  // Bytes held in memory, or -1 when the hash is not registered.
  int64_t bytes(const std::string& hex) const;
  // Frees the given complete pieces (partial ones are kept); returns the count.
  int32_t drop(const std::string& hex, const int32_t* pieces, int32_t count);
  // Frees every piece that is not complete and whose index is in `stale`.
  void forget_partial(const std::string& hex, const std::vector<int32_t>& stale);
  // Indexes of the pieces that are only partially written.
  std::vector<int32_t> partial_pieces(const std::string& hex) const;
 private:
  mutable std::mutex mutex_;
  std::unordered_map<std::string, std::shared_ptr<RamStore>> stores_;
};

libtorrent::disk_io_constructor_type hybrid_disk_io_constructor(std::shared_ptr<RamRegistry> registry);

}  // namespace transport_lt
#endif
