#include "hybrid_disk_io.hpp"

#include <algorithm>
#include <cstring>
#include <functional>
#include <map>
#include <boost/asio/post.hpp>
#include <libtorrent/aux_/vector.hpp>
#include <libtorrent/disk_buffer_holder.hpp>
#include <libtorrent/disk_interface.hpp>
#include <libtorrent/error_code.hpp>
#include <libtorrent/file_storage.hpp>
#include <libtorrent/hasher.hpp>
#include <libtorrent/io_context.hpp>
#include <libtorrent/session.hpp>
#include <libtorrent/storage_defs.hpp>

namespace lt = libtorrent;

namespace transport_lt {

std::string hex_of_hash(lt::sha1_hash const& h) {
  static constexpr char digits[] = "0123456789abcdef";
  std::string out(40, '0');
  for (int i = 0; i < 20; ++i) {
    const auto byte = static_cast<unsigned char>(h.data()[i]);
    out[i * 2] = digits[byte >> 4];
    out[i * 2 + 1] = digits[byte & 15];
  }
  return out;
}

namespace {
std::string hex_of(lt::sha1_hash const& h) { return hex_of_hash(h); }
lt::error_code no_memory() { return lt::error_code(boost::system::errc::not_enough_memory, lt::system_category()); }
lt::error_code aborted() { return boost::asio::error::operation_aborted; }
lt::error_code bad_range() { return lt::error_code(boost::system::errc::invalid_argument, lt::system_category()); }
lt::error_code unsupported() { return lt::error_code(boost::system::errc::operation_not_supported, lt::system_category()); }
}  // namespace

// One torrent's pieces in memory. Keyed by info-hash in the registry so the
// data survives remove_torrent (an eviction re-adds the torrent) and is freed
// only by RamRegistry::release.
struct RamStore {
  struct Piece {
    std::vector<char> data;
    std::vector<bool> blocks;
    int written{};
    bool complete() const { return written == static_cast<int>(blocks.size()); }
  };
  explicit RamStore(int64_t ring_bytes) : ring(ring_bytes) {}

  void attach(lt::file_storage const& f) {
    std::lock_guard<std::mutex> g(m);
    files = f;
    attached = true;
  }
  int piece_size(int piece) const { return files.piece_size(lt::piece_index_t(piece)); }

  // OOM guard: the governor keeps the store far below 2 x ring.
  lt::storage_error write(int piece, int start, char const* buf, int len) {
    std::lock_guard<std::mutex> g(m);
    if (!attached || piece < 0 || piece >= files.num_pieces()) return lt::storage_error(bad_range(), lt::operation_t::file_write);
    const int size = piece_size(piece);
    if (start < 0 || len < 0 || start + len > size) return lt::storage_error(bad_range(), lt::operation_t::file_write);
    auto it = pieces.find(piece);
    if (it == pieces.end()) {
      if (held + size > 2 * ring) return lt::storage_error(no_memory(), lt::operation_t::file_write);
      Piece p;
      // Whole piece up front: reads copy out, but hashing needs it contiguous.
      p.data.assign(static_cast<size_t>(size), 0);
      p.blocks.assign(static_cast<size_t>((size + lt::default_block_size - 1) / lt::default_block_size), false);
      held += size;
      it = pieces.emplace(piece, std::move(p)).first;
    }
    auto& p = it->second;
    std::memcpy(p.data.data() + start, buf, static_cast<size_t>(len));
    const int first = start / lt::default_block_size;
    const int last = len > 0 ? (start + len - 1) / lt::default_block_size : first - 1;
    for (int b = first; b <= last && b < static_cast<int>(p.blocks.size()); ++b)
      if (!p.blocks[static_cast<size_t>(b)]) { p.blocks[static_cast<size_t>(b)] = true; ++p.written; }
    return {};
  }

  // Copies into `out` (caller frees); a piece not held reads as aborted so
  // libtorrent ignores it instead of pausing the torrent.
  lt::storage_error read(int piece, int start, int len, std::unique_ptr<char[]>& out) {
    std::lock_guard<std::mutex> g(m);
    const auto it = pieces.find(piece);
    if (it == pieces.end()) return lt::storage_error(aborted(), lt::operation_t::file_read);
    const int size = static_cast<int>(it->second.data.size());
    if (start < 0 || start >= size) return lt::storage_error(boost::asio::error::eof, lt::operation_t::file_read);
    const int n = std::min(len, size - start);
    out.reset(new char[static_cast<size_t>(n)]);
    std::memcpy(out.get(), it->second.data.data() + start, static_cast<size_t>(n));
    return {};
  }

  lt::sha1_hash hash(int piece, lt::span<lt::sha256_hash> block_hashes, lt::storage_error& ec) {
    std::lock_guard<std::mutex> g(m);
    const auto it = pieces.find(piece);
    if (it == pieces.end()) {
      ec.operation = lt::operation_t::file_read;
      ec.ec = boost::asio::error::eof;
      return {};
    }
    if (!block_hashes.empty()) {
      const int size2 = files.piece_size2(lt::piece_index_t(piece));
      const int blocks2 = files.blocks_in_piece2(lt::piece_index_t(piece));
      char const* buf = it->second.data.data();
      int offset = 0;
      for (int k = 0; k < blocks2; ++k) {
        lt::hasher256 h2;
        const int len2 = std::min(lt::default_block_size, size2 - offset);
        h2.update({buf, len2});
        buf += len2;
        offset += len2;
        block_hashes[k] = h2.final();
      }
    }
    return lt::hasher(lt::span<char const>(it->second.data.data(), static_cast<std::ptrdiff_t>(it->second.data.size()))).final();
  }

  lt::sha256_hash hash2(int piece, int offset, lt::storage_error& ec) {
    std::lock_guard<std::mutex> g(m);
    const auto it = pieces.find(piece);
    if (it == pieces.end()) {
      ec.operation = lt::operation_t::file_read;
      ec.ec = boost::asio::error::eof;
      return {};
    }
    const int size2 = files.piece_size2(lt::piece_index_t(piece));
    const int len = std::min(lt::default_block_size, size2 - offset);
    return lt::hasher256(lt::span<char const>(it->second.data.data() + offset, len)).final();
  }

  void clear_piece(int piece) {
    std::lock_guard<std::mutex> g(m);
    erase_locked(piece);
  }
  void erase_locked(int piece) {
    const auto it = pieces.find(piece);
    if (it == pieces.end()) return;
    held -= static_cast<int64_t>(it->second.data.size());
    pieces.erase(it);
  }

  std::mutex m;
  int64_t ring;
  int64_t held{};
  bool attached{};
  lt::file_storage files;
  std::unordered_map<int, Piece> pieces;
};

void RamRegistry::reg(const std::string& hex, int64_t ring_bytes) {
  std::lock_guard<std::mutex> g(mutex_);
  auto& slot = stores_[hex];
  if (!slot) slot = std::make_shared<RamStore>(ring_bytes);
  else { std::lock_guard<std::mutex> s(slot->m); slot->ring = ring_bytes; }
}
void RamRegistry::release(const std::string& hex) {
  std::lock_guard<std::mutex> g(mutex_);
  stores_.erase(hex);
}
bool RamRegistry::registered(const std::string& hex) const {
  std::lock_guard<std::mutex> g(mutex_);
  return stores_.count(hex) != 0;
}
std::shared_ptr<RamStore> RamRegistry::find(const std::string& hex) const {
  std::lock_guard<std::mutex> g(mutex_);
  const auto it = stores_.find(hex);
  return it == stores_.end() ? nullptr : it->second;
}
int64_t RamRegistry::bytes(const std::string& hex) const {
  const auto s = find(hex);
  if (!s) return -1;
  std::lock_guard<std::mutex> g(s->m);
  return s->held;
}
int32_t RamRegistry::drop(const std::string& hex, const int32_t* pieces, int32_t count) {
  const auto s = find(hex);
  if (!s) return 0;
  std::lock_guard<std::mutex> g(s->m);
  int32_t dropped = 0;
  for (int32_t i = 0; i < count; ++i) {
    const auto it = s->pieces.find(pieces[i]);
    // A partially written piece is still being downloaded: never dropped here.
    if (it == s->pieces.end() || !it->second.complete()) continue;
    s->erase_locked(pieces[i]);
    ++dropped;
  }
  return dropped;
}
void RamRegistry::forget_partial(const std::string& hex, const std::vector<int32_t>& stale) {
  const auto s = find(hex);
  if (!s) return;
  std::lock_guard<std::mutex> g(s->m);
  for (const auto piece : stale) {
    const auto it = s->pieces.find(piece);
    if (it != s->pieces.end() && !it->second.complete()) s->erase_locked(piece);
  }
}
std::vector<int32_t> RamRegistry::partial_pieces(const std::string& hex) const {
  std::vector<int32_t> out;
  const auto s = find(hex);
  if (!s) return out;
  std::lock_guard<std::mutex> g(s->m);
  for (auto const& kv : s->pieces)
    if (!kv.second.complete()) out.push_back(kv.first);
  return out;
}

namespace {
struct HybridDiskIo final : lt::disk_interface, lt::buffer_allocator_interface {
  HybridDiskIo(lt::io_context& ioc, lt::settings_interface const& settings, lt::counters& cnt,
               std::shared_ptr<RamRegistry> registry)
      : ioc_(ioc), registry_(std::move(registry)), inner_(lt::default_disk_io_constructor(ioc, settings, cnt)) {}

  // A torrent's slot: either the inner backend's holder or a RAM store.
  struct Slot {
    lt::storage_holder inner;
    std::shared_ptr<RamStore> ram;
  };

  lt::storage_holder new_torrent(lt::storage_params const& p, std::shared_ptr<void> const& torrent) override {
    auto slot = std::make_shared<Slot>();
    slot->ram = registry_->find(hex_of(p.info_hash));
    if (slot->ram) slot->ram->attach(p.files);
    else slot->inner = inner_->new_torrent(p, torrent);
    std::lock_guard<std::mutex> g(m_);
    std::uint32_t idx;
    if (!free_.empty()) { idx = free_.back(); free_.pop_back(); slots_[idx] = std::move(slot); }
    else { idx = static_cast<std::uint32_t>(slots_.size()); slots_.push_back(std::move(slot)); }
    return lt::storage_holder(lt::storage_index_t(idx), *this);
  }

  void remove_torrent(lt::storage_index_t idx) override {
    std::shared_ptr<Slot> slot;
    {
      std::lock_guard<std::mutex> g(m_);
      const auto i = static_cast<std::uint32_t>(idx);
      if (i >= slots_.size()) return;
      slot = std::move(slots_[i]);
      free_.push_back(i);
    }
    // Destroying the slot releases the inner holder (inner->remove_torrent)
    // outside our lock; a RAM store stays in the registry.
  }

  std::shared_ptr<Slot> slot(lt::storage_index_t idx) const {
    std::lock_guard<std::mutex> g(m_);
    const auto i = static_cast<std::uint32_t>(idx);
    return i < slots_.size() ? slots_[i] : nullptr;
  }
  static lt::storage_index_t inner_idx(Slot const& s) { return s.inner; }

  void async_read(lt::storage_index_t storage, lt::peer_request const& r,
                  std::function<void(lt::disk_buffer_holder, lt::storage_error const&)> handler,
                  lt::disk_job_flags_t flags) override {
    const auto s = slot(storage);
    if (s && !s->ram) return inner_->async_read(inner_idx(*s), r, std::move(handler), flags);
    std::unique_ptr<char[]> buf;
    lt::storage_error error = s ? s->ram->read(static_cast<int>(r.piece), r.start, r.length, buf)
                                : lt::storage_error(aborted(), lt::operation_t::file_read);
    boost::asio::post(ioc_, [this, handler = std::move(handler), error, b = buf.release()] {
      handler(b ? lt::disk_buffer_holder(*this, b) : lt::disk_buffer_holder(), error);
    });
  }

  bool async_write(lt::storage_index_t storage, lt::peer_request const& r, char const* buf,
                   std::shared_ptr<lt::disk_observer> o, std::function<void(lt::storage_error const&)> handler,
                   lt::disk_job_flags_t flags) override {
    const auto s = slot(storage);
    if (s && !s->ram) return inner_->async_write(inner_idx(*s), r, buf, std::move(o), std::move(handler), flags);
    const lt::storage_error error = s ? s->ram->write(static_cast<int>(r.piece), r.start, buf, r.length)
                                      : lt::storage_error(aborted(), lt::operation_t::file_write);
    boost::asio::post(ioc_, [handler = std::move(handler), error] { handler(error); });
    return false;
  }

  void async_hash(lt::storage_index_t storage, lt::piece_index_t piece, lt::span<lt::sha256_hash> v2,
                  lt::disk_job_flags_t flags,
                  std::function<void(lt::piece_index_t, lt::sha1_hash const&, lt::storage_error const&)> handler) override {
    const auto s = slot(storage);
    if (s && !s->ram) return inner_->async_hash(inner_idx(*s), piece, v2, flags, std::move(handler));
    lt::storage_error error;
    lt::sha1_hash hash;
    if (s) hash = s->ram->hash(static_cast<int>(piece), v2, error);
    else error = lt::storage_error(aborted(), lt::operation_t::file_read);
    boost::asio::post(ioc_, [=, handler = std::move(handler)] { handler(piece, hash, error); });
  }

  void async_hash2(lt::storage_index_t storage, lt::piece_index_t piece, int offset, lt::disk_job_flags_t flags,
                   std::function<void(lt::piece_index_t, lt::sha256_hash const&, lt::storage_error const&)> handler) override {
    const auto s = slot(storage);
    if (s && !s->ram) return inner_->async_hash2(inner_idx(*s), piece, offset, flags, std::move(handler));
    lt::storage_error error;
    lt::sha256_hash hash;
    if (s) hash = s->ram->hash2(static_cast<int>(piece), offset, error);
    else error = lt::storage_error(aborted(), lt::operation_t::file_read);
    boost::asio::post(ioc_, [=, handler = std::move(handler)] { handler(piece, hash, error); });
  }

  void async_move_storage(lt::storage_index_t storage, std::string p, lt::move_flags_t flags,
                          std::function<void(lt::status_t, std::string const&, lt::storage_error const&)> handler) override {
    const auto s = slot(storage);
    if (s && !s->ram) return inner_->async_move_storage(inner_idx(*s), std::move(p), flags, std::move(handler));
    boost::asio::post(ioc_, [=, handler = std::move(handler)] {
      handler(lt::disk_status::fatal_disk_error, p, lt::storage_error(unsupported()));
    });
  }

  void async_release_files(lt::storage_index_t storage, std::function<void()> handler) override {
    const auto s = slot(storage);
    if (s && !s->ram) return inner_->async_release_files(inner_idx(*s), std::move(handler));
    if (handler) boost::asio::post(ioc_, std::move(handler));
  }

  void async_check_files(lt::storage_index_t storage, lt::add_torrent_params const* resume_data,
                         lt::aux::vector<std::string, lt::file_index_t> links,
                         std::function<void(lt::status_t, lt::storage_error const&)> handler) override {
    const auto s = slot(storage);
    if (s && !s->ram) return inner_->async_check_files(inner_idx(*s), resume_data, std::move(links), std::move(handler));
    boost::asio::post(ioc_, [handler = std::move(handler)] { handler(lt::status_t{}, lt::storage_error()); });
  }

  void async_stop_torrent(lt::storage_index_t storage, std::function<void()> handler) override {
    const auto s = slot(storage);
    if (s && !s->ram) return inner_->async_stop_torrent(inner_idx(*s), std::move(handler));
    if (handler) boost::asio::post(ioc_, std::move(handler));
  }

  void async_rename_file(lt::storage_index_t storage, lt::file_index_t index, std::string name,
                         std::function<void(std::string const&, lt::file_index_t, lt::storage_error const&)> handler) override {
    const auto s = slot(storage);
    if (s && !s->ram) return inner_->async_rename_file(inner_idx(*s), index, std::move(name), std::move(handler));
    boost::asio::post(ioc_, [=, handler = std::move(handler)] { handler(name, index, lt::storage_error()); });
  }

  void async_delete_files(lt::storage_index_t storage, lt::remove_flags_t options,
                          std::function<void(lt::storage_error const&)> handler) override {
    const auto s = slot(storage);
    if (s && !s->ram) return inner_->async_delete_files(inner_idx(*s), options, std::move(handler));
    // Nothing is on disk; the store itself is freed by RamRegistry::release.
    boost::asio::post(ioc_, [handler = std::move(handler)] { handler(lt::storage_error()); });
  }

  void async_set_file_priority(lt::storage_index_t storage, lt::aux::vector<lt::download_priority_t, lt::file_index_t> prio,
                               std::function<void(lt::storage_error const&, lt::aux::vector<lt::download_priority_t, lt::file_index_t>)> handler) override {
    const auto s = slot(storage);
    if (s && !s->ram) return inner_->async_set_file_priority(inner_idx(*s), std::move(prio), std::move(handler));
    // No files to create or delete in memory: accepted as is.
    boost::asio::post(ioc_, [prio = std::move(prio), handler = std::move(handler)]() mutable {
      handler(lt::storage_error(), std::move(prio));
    });
  }

  void async_clear_piece(lt::storage_index_t storage, lt::piece_index_t index, std::function<void(lt::piece_index_t)> handler) override {
    const auto s = slot(storage);
    if (s && !s->ram) return inner_->async_clear_piece(inner_idx(*s), index, std::move(handler));
    if (s) s->ram->clear_piece(static_cast<int>(index));
    boost::asio::post(ioc_, [=, handler = std::move(handler)] { handler(index); });
  }

  void update_stats_counters(lt::counters& c) const override { inner_->update_stats_counters(c); }

  std::vector<lt::open_file_state> get_status(lt::storage_index_t storage) const override {
    const auto s = slot(storage);
    if (s && !s->ram) return inner_->get_status(inner_idx(*s));
    return {};
  }

  void abort(bool wait) override { inner_->abort(wait); }
  void submit_jobs() override { inner_->submit_jobs(); }
  void settings_updated() override { inner_->settings_updated(); }

  // Only RAM read buffers come through here (copies made by async_read);
  // buffers read by the inner backend are freed by the inner allocator.
  void free_disk_buffer(char* b) override { delete[] b; }
  void free_multiple_buffers(lt::span<char*> bufs) override { for (char* b : bufs) delete[] b; }
#if TORRENT_DEBUG_BUFFER_POOL
  void rename_buffer(char*, char const*) override {}
#endif

 private:
  lt::io_context& ioc_;
  std::shared_ptr<RamRegistry> registry_;
  // inner_ is declared before slots_: slots (and their inner holders) are
  // destroyed first, while the inner backend is still alive.
  std::unique_ptr<lt::disk_interface> inner_;
  mutable std::mutex m_;
  std::vector<std::shared_ptr<Slot>> slots_;
  std::vector<std::uint32_t> free_;
};
}  // namespace

lt::disk_io_constructor_type hybrid_disk_io_constructor(std::shared_ptr<RamRegistry> registry) {
  return [registry](lt::io_context& ioc, lt::settings_interface const& settings, lt::counters& cnt)
             -> std::unique_ptr<lt::disk_interface> {
    return std::make_unique<HybridDiskIo>(ioc, settings, cnt, registry);
  };
}

}  // namespace transport_lt
