import Compression
import Foundation
import StackAntCore

/// Baseline TIFF decoder for the variants ImageIO refuses or decodes differently from cv2.
///
/// ffmpeg writes video frames as 8-bit YCbCr TIFF with chroma subsampling (PackBits by
/// default). ImageIO cannot decode those at all once compressed, and decodes the
/// uncompressed ones with its own colour conversion. cv2 goes through libtiff's
/// TIFFReadRGBA*, so YCbCr is converted here with libtiff's fixed-point tables and
/// nearest-neighbour chroma, which reproduces cv2.imread bit-exactly.
///
/// Covers strips and tiles, chunky and planar layouts, none/LZW/Deflate/PackBits,
/// horizontal predictor, 8/16-bit unsigned gray and RGB, 8-bit YCbCr.
enum TIFFDecoder {
    /// Decodes `url` in-house when ImageIO would not match cv2 on it (YCbCr), nil otherwise.
    static func decodeIfPreferred(_ url: URL) throws -> DecodedPlanes? {
        guard let data = mappedTIFF(url) else { return nil }
        return try data.withUnsafeBytes { raw -> DecodedPlanes? in
            guard let tiff = try? TIFFFile(bytes: raw), tiff.prefersInHouse else { return nil }
            return try tiff.decode(url: url)
        }
    }

    /// Decodes `url` regardless of variant; throws for anything outside the supported subset.
    static func decode(_ url: URL) throws -> DecodedPlanes {
        guard let data = mappedTIFF(url) else { throw StackAntError.unreadableInput(url.path) }
        return try data.withUnsafeBytes { raw in try TIFFFile(bytes: raw).decode(url: url) }
    }

    private static func mappedTIFF(_ url: URL) -> Data? {
        guard let data = try? Data(contentsOf: url, options: .alwaysMapped), data.count >= 8 else { return nil }
        let magic = data.prefix(4)
        guard magic.elementsEqual([0x49, 0x49, 0x2A, 0x00]) || magic.elementsEqual([0x4D, 0x4D, 0x00, 0x2A]) else {
            return nil
        }
        return data
    }
}

struct TIFFError: Error {
    let reason: String
}

private enum Tag: UInt16 {
    case width = 256, height = 257, bitsPerSample = 258, compression = 259, photometric = 262
    case stripOffsets = 273, samplesPerPixel = 277, rowsPerStrip = 278, stripByteCounts = 279
    case planarConfig = 284, predictor = 317, tileWidth = 322, tileLength = 323
    case tileOffsets = 324, tileByteCounts = 325, sampleFormat = 339
    case ycbcrCoefficients = 529, ycbcrSubsampling = 530, referenceBlackWhite = 532
}

private enum TIFFCompression: Int {
    case none = 1, lzw = 5, deflate = 8, packBits = 32773, adobeDeflate = 32946
}

private enum Photometric: Int {
    case minIsBlack = 1, rgb = 2, ycbcr = 6
}

/// The first IFD of a classic (non-Big) TIFF, parsed over a borrowed buffer.
private struct TIFFFile {
    let bytes: UnsafeRawBufferPointer
    let little: Bool
    let fields: [UInt16: [Double]]

    let width: Int
    let height: Int
    let bits: Int
    let samples: Int
    let compressionTag: Int
    let photometricTag: Int
    let planar: Bool

    init(bytes: UnsafeRawBufferPointer) throws {
        self.bytes = bytes
        guard bytes.count >= 8 else { throw TIFFError(reason: "truncated header") }
        little = bytes[0] == 0x49
        let reader = ByteReader(bytes: bytes, little: little)
        guard reader.u16(2) == 42 else { throw TIFFError(reason: "not a classic TIFF") }
        guard let ifd = reader.u32(4).map(Int.init), let count = reader.u16(ifd).map(Int.init) else {
            throw TIFFError(reason: "truncated IFD")
        }
        var fields: [UInt16: [Double]] = [:]
        for i in 0..<count {
            let entry = ifd + 2 + 12 * i
            guard let tag = reader.u16(entry), let type = reader.u16(entry + 2), let n = reader.u32(entry + 4) else {
                throw TIFFError(reason: "truncated IFD entry")
            }
            guard Tag(rawValue: tag) != nil, let values = reader.values(type: type, count: Int(n), entry: entry) else {
                continue
            }
            fields[tag] = values
        }
        self.fields = fields

        func int(_ tag: Tag, _ fallback: Int? = nil) throws -> Int {
            if let v = fields[tag.rawValue]?.first { return Int(v) }
            if let fallback { return fallback }
            throw TIFFError(reason: "missing tag \(tag.rawValue)")
        }
        width = try int(.width)
        height = try int(.height)
        samples = try int(.samplesPerPixel, 1)
        bits = try int(.bitsPerSample, 1)
        compressionTag = try int(.compression, 1)
        photometricTag = try int(.photometric)
        planar = try int(.planarConfig, 1) == 2
        guard width > 0, height > 0, width <= 1 << 16, height <= 1 << 16 else {
            throw TIFFError(reason: "unsupported size \(width)x\(height)")
        }
        if let all = fields[Tag.bitsPerSample.rawValue], all.contains(where: { Int($0) != bits }) {
            throw TIFFError(reason: "mixed bits per sample")
        }
    }

    /// YCbCr outside JPEG: ImageIO either fails or converts differently from libtiff.
    var prefersInHouse: Bool { photometricTag == Photometric.ycbcr.rawValue && compressionTag != 6 && compressionTag != 7 }

    private func ints(_ tag: Tag) -> [Int]? { fields[tag.rawValue]?.map { Int($0) } }

    func decode(url: URL) throws -> DecodedPlanes {
        do {
            return try decodeChecked()
        } catch let error as TIFFError {
            throw StackAntError.unreadableInput("\(url.path) (\(error.reason))")
        }
    }

    private func decodeChecked() throws -> DecodedPlanes {
        guard let compression = TIFFCompression(rawValue: compressionTag) else {
            throw TIFFError(reason: "compression \(compressionTag) not supported")
        }
        guard let photometric = Photometric(rawValue: photometricTag) else {
            throw TIFFError(reason: "photometric \(photometricTag) not supported")
        }
        if let format = ints(.sampleFormat)?.first, format != 1 {
            throw TIFFError(reason: "sample format \(format) not supported")
        }
        let predictor = ints(.predictor)?.first ?? 1
        guard predictor == 1 || predictor == 2 else { throw TIFFError(reason: "predictor \(predictor) not supported") }

        let colorSamples = photometric == .minIsBlack ? 1 : 3
        guard samples >= colorSamples else { throw TIFFError(reason: "\(samples) samples per pixel") }
        guard bits == 8 || (bits == 16 && photometric != .ycbcr) else {
            throw TIFFError(reason: "\(bits)-bit \(photometric) not supported")
        }

        var subH = 1, subV = 1
        if photometric == .ycbcr {
            let sub = ints(.ycbcrSubsampling) ?? [2, 2]
            subH = sub.first ?? 2
            subV = sub.count > 1 ? sub[1] : 2
            guard [1, 2, 4].contains(subH), [1, 2, 4].contains(subV) else {
                throw TIFFError(reason: "YCbCr subsampling \(subH)x\(subV) not supported")
            }
            guard samples == 3 else { throw TIFFError(reason: "YCbCr with \(samples) samples") }
            if subH * subV > 1 && (planar || predictor != 1) {
                throw TIFFError(reason: "subsampled YCbCr must be chunky without predictor")
            }
        }

        let layout = try ChunkLayout(file: self)
        let planes = (0..<3).map { _ in Plane(width: width, height: height, zero: false) }
        let storedPlanes = planar ? samples : 1
        let samplesPerPixelInChunk = planar ? 1 : samples
        let bytesPerSample = bits / 8
        let subsampled = subH * subV > 1
        let converter = photometric == .ycbcr ? YCbCrConverter(file: self) : nil
        var scratch = [UInt8]()

        for plane in 0..<storedPlanes {
            // Only colour samples are read; extra (alpha) planes are skipped like cv2's ANYCOLOR does.
            if plane >= colorSamples { break }
            for chunk in 0..<layout.chunksPerPlane {
                let index = plane * layout.chunksPerPlane + chunk
                let geometry = layout.geometry(chunk)
                let rowBytes: Int
                let rows: Int
                if subsampled {
                    let blocksAcross = (geometry.dataWidth + subH - 1) / subH
                    rowBytes = blocksAcross * (subH * subV + 2)
                    rows = (geometry.dataRows + subV - 1) / subV
                } else {
                    rowBytes = (geometry.dataWidth * samplesPerPixelInChunk * bits + 7) / 8
                    rows = geometry.dataRows
                }
                let expected = rowBytes * rows
                try layout.read(index: index, expected: expected, compression: compression, into: &scratch)
                if bits == 16 && !little { swapBytes16(&scratch, count: expected) }
                if predictor == 2 {
                    undoPredictor(&scratch, rowBytes: rowBytes, rows: rows, samples: samplesPerPixelInChunk, bits: bits)
                }
                try scratch.withUnsafeBufferPointer { buffer in
                    guard let base = buffer.baseAddress else { throw TIFFError(reason: "empty chunk") }
                    if let converter, subsampled {
                        converter.placeSubsampled(base, geometry: geometry, rowBytes: rowBytes, subH: subH, subV: subV,
                                                  into: planes)
                    } else if let converter {
                        converter.placeFull(base, geometry: geometry, rowBytes: rowBytes, planar: planar,
                                            plane: plane, samples: samples, into: planes)
                    } else {
                        placeSamples(base, geometry: geometry, rowBytes: rowBytes, plane: plane,
                                     samplesInChunk: samplesPerPixelInChunk, colorSamples: colorSamples,
                                     bytesPerSample: bytesPerSample, into: planes)
                    }
                }
            }
        }
        if let converter, planar, !subsampled { converter.convertPlanarInPlace(planes) }
        if colorSamples == 1 {
            planes[1].p.update(from: planes[0].p, count: planes[0].count)
            planes[2].p.update(from: planes[0].p, count: planes[0].count)
        }
        return DecodedPlanes(planes: planes, sixteenBit: bits > 8)
    }

    /// Copies gray/RGB samples of one chunk into the output planes (native-endian after swapping).
    private func placeSamples(_ base: UnsafePointer<UInt8>, geometry g: ChunkGeometry, rowBytes: Int, plane: Int,
                              samplesInChunk: Int, colorSamples: Int, bytesPerSample: Int, into planes: [Plane]) {
        let k: Float = bytesPerSample == 2 ? 1.0 / 65535.0 : 1.0 / 255.0
        let targets = planar ? [plane] : Array(0..<colorSamples)
        for y in 0..<g.visibleRows {
            let row = UnsafeRawPointer(base + y * rowBytes)
            for (slot, target) in targets.enumerated() {
                let out = planes[target].p + (g.y0 + y) * width + g.x0
                let sampleIndex = planar ? 0 : slot
                if bytesPerSample == 1 {
                    for x in 0..<g.visibleWidth {
                        out[x] = Float(row.load(fromByteOffset: x * samplesInChunk + sampleIndex, as: UInt8.self)) * k
                    }
                } else {
                    for x in 0..<g.visibleWidth {
                        let v = row.loadUnaligned(fromByteOffset: 2 * (x * samplesInChunk + sampleIndex), as: UInt16.self)
                        out[x] = Float(v) * k
                    }
                }
            }
        }
    }
}

// MARK: - Chunks

private struct ChunkGeometry {
    let x0: Int
    let y0: Int
    /// Pixels stored per row / rows stored in the chunk (tiles are padded, the last strip is not).
    let dataWidth: Int
    let dataRows: Int
    /// The part of the chunk that lies inside the image.
    let visibleWidth: Int
    let visibleRows: Int
}

private struct ChunkLayout {
    let file: TIFFFile
    let offsets: [Int]
    let byteCounts: [Int]?
    let tiled: Bool
    let chunkWidth: Int
    let chunkHeight: Int
    let across: Int
    let chunksPerPlane: Int

    init(file: TIFFFile) throws {
        self.file = file
        let fields = file.fields
        if let tw = fields[Tag.tileWidth.rawValue]?.first, let th = fields[Tag.tileLength.rawValue]?.first {
            guard let offsets = fields[Tag.tileOffsets.rawValue] else { throw TIFFError(reason: "tiles without offsets") }
            tiled = true
            chunkWidth = Int(tw)
            chunkHeight = Int(th)
            // Chunk buffers are sized from the tile, so a corrupt tile size must not reach the
            // allocator; real tiles are at most the image padded to a 1024-pixel tile.
            guard chunkWidth > 0, chunkHeight > 0, chunkWidth <= max(file.width, 1024) + 16,
                  chunkHeight <= max(file.height, 1024) + 16
            else { throw TIFFError(reason: "bad tile size \(chunkWidth)x\(chunkHeight)") }
            self.offsets = offsets.map { Int($0) }
            byteCounts = fields[Tag.tileByteCounts.rawValue]?.map { Int($0) }
        } else {
            guard let offsets = fields[Tag.stripOffsets.rawValue] else { throw TIFFError(reason: "no strip offsets") }
            tiled = false
            chunkWidth = file.width
            let rps = fields[Tag.rowsPerStrip.rawValue]?.first.map { Int($0) } ?? file.height
            chunkHeight = max(1, min(rps, file.height))
            self.offsets = offsets.map { Int($0) }
            byteCounts = fields[Tag.stripByteCounts.rawValue]?.map { Int($0) }
        }
        across = (file.width + chunkWidth - 1) / chunkWidth
        let down = (file.height + chunkHeight - 1) / chunkHeight
        chunksPerPlane = across * down
        let planes = file.planar ? file.samples : 1
        guard offsets.count >= chunksPerPlane * planes else {
            throw TIFFError(reason: "\(offsets.count) chunks, expected \(chunksPerPlane * planes)")
        }
        if let byteCounts, byteCounts.count < offsets.count { throw TIFFError(reason: "short byte counts") }
    }

    func geometry(_ chunk: Int) -> ChunkGeometry {
        let x0 = (chunk % across) * chunkWidth
        let y0 = (chunk / across) * chunkHeight
        let visibleRows = min(chunkHeight, file.height - y0)
        return ChunkGeometry(
            x0: x0, y0: y0, dataWidth: chunkWidth, dataRows: tiled ? chunkHeight : visibleRows,
            visibleWidth: min(chunkWidth, file.width - x0), visibleRows: visibleRows)
    }

    /// Decompresses chunk `index` into `out` (resized to exactly `expected` bytes).
    func read(index: Int, expected: Int, compression: TIFFCompression, into out: inout [UInt8]) throws {
        let bytes = file.bytes
        let offset = offsets[index]
        let count: Int
        if let byteCounts {
            count = byteCounts[index]
        } else if compression == .none {
            count = expected
        } else {
            throw TIFFError(reason: "compressed data without byte counts")
        }
        guard offset >= 0, count >= 0, offset <= bytes.count, count <= bytes.count - offset,
              let base = bytes.baseAddress
        else { throw TIFFError(reason: "chunk \(index) outside the file") }
        let src = UnsafeBufferPointer(start: (base + offset).assumingMemoryBound(to: UInt8.self), count: count)
        if out.count != expected { out = [UInt8](repeating: 0, count: expected) }
        let produced: Int = try out.withUnsafeMutableBufferPointer { dst in
            switch compression {
            case .none:
                let n = min(count, expected)
                if let d = dst.baseAddress, let s = src.baseAddress { d.update(from: s, count: n) }
                return n
            case .packBits: return unpackBits(src, into: dst)
            case .lzw: return try decodeLZW(src, into: dst)
            case .deflate, .adobeDeflate: return try inflateZlib(src, into: dst)
            }
        }
        // libtiff zero-fills a short chunk and warns; a short chunk is treated as corrupt here.
        guard produced == expected else {
            throw TIFFError(reason: "chunk \(index) decoded to \(produced) bytes, expected \(expected)")
        }
    }
}

// MARK: - Codecs

private func unpackBits(_ src: UnsafeBufferPointer<UInt8>, into dst: UnsafeMutableBufferPointer<UInt8>) -> Int {
    var i = 0, o = 0
    let n = src.count, cap = dst.count
    while i < n && o < cap {
        let header = Int(Int8(bitPattern: src[i]))
        i += 1
        if header >= 0 {
            let run = min(header + 1, n - i, cap - o)
            for k in 0..<run { dst[o + k] = src[i + k] }
            i += header + 1
            o += run
        } else if header != -128 {
            guard i < n else { break }
            let run = min(1 - header, cap - o)
            let value = src[i]
            i += 1
            for k in 0..<run { dst[o + k] = value }
            o += run
        }
    }
    return o
}

/// TIFF 6.0 LZW: MSB-first codes of 9...12 bits with the "early change" width bump.
private func decodeLZW(_ src: UnsafeBufferPointer<UInt8>, into dst: UnsafeMutableBufferPointer<UInt8>) throws -> Int {
    if src.count >= 2 && src[0] == 0 && (src[1] & 0x01) != 0 {
        throw TIFFError(reason: "old-style LZW not supported")
    }
    let clear = 256, eoi = 257
    var prefix = [Int16](repeating: -1, count: 4096)
    var suffix = [UInt8](repeating: 0, count: 4096)
    var first = [UInt8](repeating: 0, count: 4096)
    var length = [Int](repeating: 0, count: 4096)
    for c in 0..<256 {
        suffix[c] = UInt8(c)
        first[c] = UInt8(c)
        length[c] = 1
    }
    var nextCode = 258
    var width = 9
    var bitBuffer: UInt32 = 0
    var bitCount = 0
    var pos = 0
    var o = 0
    var previous = -1
    let cap = dst.count

    func emit(_ code: Int) {
        let len = length[code]
        let end = min(o + len, cap)
        var c = code
        var k = o + len - 1
        while c >= 0 {
            if k < end { dst[k] = suffix[c] }
            k -= 1
            c = Int(prefix[c])
        }
        o = end
    }

    while o < cap {
        while bitCount < width {
            guard pos < src.count else { return o }
            bitBuffer = (bitBuffer << 8) | UInt32(src[pos])
            pos += 1
            bitCount += 8
        }
        let code = Int((bitBuffer >> UInt32(bitCount - width)) & ((1 << UInt32(width)) - 1))
        bitCount -= width
        if code == eoi { break }
        if code == clear {
            nextCode = 258
            width = 9
            previous = -1
            continue
        }
        if previous < 0 {
            guard code < 256 else { throw TIFFError(reason: "LZW stream starts with code \(code)") }
            emit(code)
            previous = code
            continue
        }
        let firstByte: UInt8
        if code < nextCode {
            firstByte = first[code]
        } else if code == nextCode {
            firstByte = first[previous]
        } else {
            throw TIFFError(reason: "LZW code \(code) out of range")
        }
        if nextCode < 4096 {
            prefix[nextCode] = Int16(previous)
            suffix[nextCode] = firstByte
            first[nextCode] = first[previous]
            length[nextCode] = length[previous] + 1
            nextCode += 1
        }
        emit(code)
        previous = code
        if nextCode + 1 >= (1 << width) && width < 12 { width += 1 }
    }
    return o
}

private func inflateZlib(_ src: UnsafeBufferPointer<UInt8>, into dst: UnsafeMutableBufferPointer<UInt8>) throws -> Int {
    // COMPRESSION_ZLIB is raw deflate: skip the 2-byte zlib header (no preset dictionary allowed).
    guard src.count > 2, (src[0] & 0x0F) == 8, (src[1] & 0x20) == 0, let base = src.baseAddress,
          let out = dst.baseAddress
    else { throw TIFFError(reason: "bad zlib header") }
    let n = compression_decode_buffer(out, dst.count, base + 2, src.count - 2, nil, COMPRESSION_ZLIB)
    guard n > 0 else { throw TIFFError(reason: "inflate failed") }
    return n
}

private func swapBytes16(_ buffer: inout [UInt8], count: Int) {
    var i = 0
    while i + 1 < count {
        buffer.swapAt(i, i + 1)
        i += 2
    }
}

private func undoPredictor(_ buffer: inout [UInt8], rowBytes: Int, rows: Int, samples: Int, bits: Int) {
    buffer.withUnsafeMutableBytes { raw in
        guard let base = raw.baseAddress else { return }
        for y in 0..<rows {
            let row = base + y * rowBytes
            if bits == 8 {
                let p = row.assumingMemoryBound(to: UInt8.self)
                for i in samples..<rowBytes { p[i] = p[i] &+ p[i - samples] }
            } else {
                let count = rowBytes / 2
                guard count > samples else { continue }
                for i in samples..<count {
                    let a = row.loadUnaligned(fromByteOffset: 2 * i, as: UInt16.self)
                    let b = row.loadUnaligned(fromByteOffset: 2 * (i - samples), as: UInt16.self)
                    row.storeBytes(of: a &+ b, toByteOffset: 2 * i, as: UInt16.self)
                }
            }
        }
    }
}

// MARK: - YCbCr

/// libtiff's TIFFYCbCrToRGB (tif_color.c), table for table.
private struct YCbCrConverter {
    let crR: [Int32]
    let cbB: [Int32]
    let crG: [Int32]
    let cbG: [Int32]
    let yTab: [Int32]

    init(file: TIFFFile) {
        let luma = file.fields[Tag.ycbcrCoefficients.rawValue].flatMap { $0.count == 3 ? $0.map(Float.init) : nil }
            ?? [0.299, 0.587, 0.114]
        let rbw = file.fields[Tag.referenceBlackWhite.rawValue].flatMap { $0.count == 6 ? $0.map(Float.init) : nil }
            ?? [0, 255, 128, 255, 128, 255]
        let shift = 16
        func fix(_ x: Float) -> Int32 { Int32(Double(x) * Double(1 << shift) + 0.5) }
        func clamp(_ v: Float, _ lo: Float, _ hi: Float) -> Float { v < lo ? lo : (v > hi ? hi : v) }
        func code2V(_ c: Int, _ rb: Float, _ rw: Float, _ cr: Float) -> Float {
            let d = rw - rb != 0 ? rw - rb : 1
            return (Float(c) - rb) * cr / d
        }
        let f1 = 2 - 2 * luma[0]
        let d1 = fix(clamp(f1, 0, 2))
        let f2 = luma[0] * f1 / luma[1]
        let d2 = -fix(clamp(f2, 0, 2))
        let f3 = 2 - 2 * luma[2]
        let d3 = fix(clamp(f3, 0, 2))
        let f4 = luma[2] * f3 / luma[1]
        let d4 = -fix(clamp(f4, 0, 2))
        let half: Int32 = 1 << Int32(shift - 1)
        var crR = [Int32](), cbB = [Int32](), crG = [Int32](), cbG = [Int32](), yTab = [Int32]()
        for i in 0..<256 {
            let x = i - 128
            let cr = Int32(clamp(code2V(x, rbw[4] - 128, rbw[5] - 128, 127), -128 * 32, 128 * 32))
            let cb = Int32(clamp(code2V(x, rbw[2] - 128, rbw[3] - 128, 127), -128 * 32, 128 * 32))
            crR.append((d1 &* cr &+ half) >> Int32(shift))
            cbB.append((d3 &* cb &+ half) >> Int32(shift))
            crG.append(d2 &* cr)
            cbG.append(d4 &* cb &+ half)
            yTab.append(Int32(clamp(code2V(x + 128, rbw[0], rbw[1], 255), -128 * 32, 128 * 32)))
        }
        (self.crR, self.cbB, self.crG, self.cbG, self.yTab) = (crR, cbB, crG, cbG, yTab)
    }

    @inline(__always)
    private func rgb(_ y: UInt8, _ cb: UInt8, _ cr: UInt8) -> (Float, Float, Float) {
        let yy = yTab[Int(y)]
        let r = yy + crR[Int(cr)]
        let g = yy + ((cbG[Int(cb)] &+ crG[Int(cr)]) >> 16)
        let b = yy + cbB[Int(cb)]
        let k: Float = 1.0 / 255.0
        return (Float(min(max(r, 0), 255)) * k, Float(min(max(g, 0), 255)) * k, Float(min(max(b, 0), 255)) * k)
    }

    /// Blocks of subH x subV luma samples followed by one Cb and one Cr; chroma is replicated.
    func placeSubsampled(_ base: UnsafePointer<UInt8>, geometry g: ChunkGeometry, rowBytes: Int, subH: Int, subV: Int,
                         into planes: [Plane]) {
        let blockBytes = subH * subV + 2
        let blocksAcross = (g.dataWidth + subH - 1) / subH
        let w = planes[0].width
        let rp = planes[0].p, gp = planes[1].p, bp = planes[2].p
        let blockRows = (g.visibleRows + subV - 1) / subV
        for by in 0..<blockRows {
            let row = base + by * rowBytes
            for bx in 0..<blocksAcross {
                let block = row + bx * blockBytes
                let cb = block[subH * subV], cr = block[subH * subV + 1]
                for j in 0..<subV {
                    let y = by * subV + j
                    guard y < g.visibleRows else { break }
                    for i in 0..<subH {
                        let x = bx * subH + i
                        guard x < g.visibleWidth else { break }
                        let (r, gg, b) = rgb(block[j * subH + i], cb, cr)
                        let o = (g.y0 + y) * w + g.x0 + x
                        rp[o] = r
                        gp[o] = gg
                        bp[o] = b
                    }
                }
            }
        }
    }

    /// 1x1 YCbCr: chunky data converts directly; planar data is staged as raw codes.
    func placeFull(_ base: UnsafePointer<UInt8>, geometry g: ChunkGeometry, rowBytes: Int, planar: Bool, plane: Int,
                   samples: Int, into planes: [Plane]) {
        let w = planes[0].width
        for y in 0..<g.visibleRows {
            let row = base + y * rowBytes
            let o = (g.y0 + y) * w + g.x0
            if planar {
                let out = planes[plane].p + o
                for x in 0..<g.visibleWidth { out[x] = Float(row[x]) }
            } else {
                for x in 0..<g.visibleWidth {
                    let px = row + x * samples
                    let (r, gg, b) = rgb(px[0], px[1], px[2])
                    planes[0].p[o + x] = r
                    planes[1].p[o + x] = gg
                    planes[2].p[o + x] = b
                }
            }
        }
    }

    func convertPlanarInPlace(_ planes: [Plane]) {
        let rp = planes[0].p, gp = planes[1].p, bp = planes[2].p
        for i in 0..<planes[0].count {
            let (r, g, b) = rgb(UInt8(rp[i]), UInt8(gp[i]), UInt8(bp[i]))
            rp[i] = r
            gp[i] = g
            bp[i] = b
        }
    }
}

// MARK: - Byte access

private struct ByteReader {
    let bytes: UnsafeRawBufferPointer
    let little: Bool

    func u16(_ offset: Int) -> UInt16? {
        guard offset >= 0, offset + 2 <= bytes.count else { return nil }
        let v = bytes.loadUnaligned(fromByteOffset: offset, as: UInt16.self)
        return little ? UInt16(littleEndian: v) : UInt16(bigEndian: v)
    }

    func u32(_ offset: Int) -> UInt32? {
        guard offset >= 0, offset + 4 <= bytes.count else { return nil }
        let v = bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self)
        return little ? UInt32(littleEndian: v) : UInt32(bigEndian: v)
    }

    /// Numeric values of one IFD entry; nil for unsupported types or out-of-file data.
    func values(type: UInt16, count: Int, entry: Int) -> [Double]? {
        let size: Int
        switch type {
        case 1, 6, 7: size = 1
        case 3, 8: size = 2
        case 4, 9, 11: size = 4
        case 5, 10, 12: size = 8
        default: return nil
        }
        guard count > 0, count <= 1 << 24 else { return nil }
        let total = size * count
        let start: Int
        if total <= 4 {
            start = entry + 8
        } else {
            guard let offset = u32(entry + 8) else { return nil }
            start = Int(offset)
        }
        guard start >= 0, total <= bytes.count - start else { return nil }
        var out = [Double]()
        out.reserveCapacity(count)
        for i in 0..<count {
            let o = start + i * size
            switch type {
            case 1, 7: out.append(Double(bytes[o]))
            case 6: out.append(Double(Int8(bitPattern: bytes[o])))
            case 3: out.append(Double(u16(o) ?? 0))
            case 8: out.append(Double(Int16(bitPattern: u16(o) ?? 0)))
            case 4: out.append(Double(u32(o) ?? 0))
            case 9: out.append(Double(Int32(bitPattern: u32(o) ?? 0)))
            case 11: out.append(Double(Float(bitPattern: u32(o) ?? 0)))
            case 5, 10:
                let num = u32(o) ?? 0, den = u32(o + 4) ?? 1
                let n = type == 5 ? Double(num) : Double(Int32(bitPattern: num))
                let d = type == 5 ? Double(den) : Double(Int32(bitPattern: den))
                out.append(d == 0 ? 0 : n / d)
            default:
                let hi = UInt64(u32(little ? o + 4 : o) ?? 0), lo = UInt64(u32(little ? o : o + 4) ?? 0)
                out.append(Double(bitPattern: hi << 32 | lo))
            }
        }
        return out
    }
}
