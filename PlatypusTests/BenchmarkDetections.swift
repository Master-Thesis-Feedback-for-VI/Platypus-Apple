//
//  BenchmarkDetections.swift
//  Platypus
//
//  Created by Yann Bernard on 12.12.26.
//

import XCTest

@testable import Platypus

struct SingleBenchRow {
    let id = UUID()
    let variant: String
    var detMin, detMedian, detAvg, detP95, detMax: Double?
    var depthAvg: Double?
    var progress = ""
}

final class ModelBenchmarks: XCTestCase {
    private let bench = PlatyLogger(tag: "benchmark")

    private let test_imgs_path: [String] = {
        for bundle in [Bundle(for: ModelBenchmarks.self), .main] {
            let paths = bundle.paths(
                forResourcesOfType: "png",
                inDirectory: "BenchmarkImgs"
            )
            if !paths.isEmpty { return paths.sorted() }
        }
        return []
    }()

    private let variants: [(String, ModelVariant)] = [
        ("nano", .nano),
        ("small", .small),
        ("medium", .medium),
        ("large", .large),
    ]
    private let dl = FileManager.default.urls(
        for: .cachesDirectory,
        in: .userDomainMask
    ).first!.path

    private var warmupRuns: Int { test_imgs_path.count }
    private let iterations = 10

    private typealias BenchSample = (
        variant: String, image: String, iteration: Int, ms: Double
    )

    func testAllVariants() throws {
        MINIMUM_LOG_LEVEL = .info
        bench.log(
            "env: os=\(ProcessInfo.processInfo.operatingSystemVersionString) "
                + "thermal=\(ProcessInfo.processInfo.thermalState.rawValue) "
                + "imgs=\(test_imgs_path.count) iterations=\(iterations)",
            level: .info
        )

        var allRows: [SingleBenchRow] = []
        var allSamples: [BenchSample] = []
        for (name, variant) in variants {
            bench.log("init \(name) …", level: .info)
            do {
                let recognizer = try awaitSync {
                    try await ImageRecognizer(
                        modelVariant: variant,
                        downlaodPath: self.dl
                    )
                }
                let (rows, samples) = try measureVariant(
                    name: name,
                    recognizer: recognizer
                )
                allRows += rows
                allSamples += samples
            } catch {
                XCTFail("Could not init ImageRecognizer: \(error)")
            }
        }

        if !allSamples.isEmpty {
            attach(samples: allSamples)
        }

        print(
            "variant   | progress            | min     | median  | avg     | p95     | max"
        )
        for r in allRows {
            print(
                "\(r.variant.padding(toLength: 9, withPad: " ", startingAt: 0)) | "
                    + "\(r.progress.padding(toLength: 19, withPad: " ", startingAt: 0)) | "
                    + "\(fmt(r.detMin)) | \(fmt(r.detMedian)) | \(fmt(r.detAvg)) | \(fmt(r.detP95)) | \(fmt(r.detMax))"
            )
        }
    }

    private func measureVariant(name: String, recognizer: ImageRecognizer)
        throws -> (rows: [SingleBenchRow], samples: [BenchSample])
    {
        guard let warmupPath = test_imgs_path.first else {
            XCTFail("No benchmark images found in BenchmarkImgs")
            return (rows: [], samples: [])
        }

        for _ in 0..<warmupRuns {
            _ = try awaitSync {
                try await recognizeObjectsInImage(
                    path: warmupPath,
                    imageRecognizer: recognizer,
                    confidenceLimit: 0.3
                )
            }
        }

        var rows: [SingleBenchRow] = []
        var allSamples: [Double] = []
        var records: [BenchSample] = []

        for (index, path) in test_imgs_path.enumerated() {
            let imageName = (path as NSString).lastPathComponent
            var samples: [Double] = []
            samples.reserveCapacity(iterations)

            for i in 0..<iterations {
                let ms = try awaitSync { () async throws -> Double in
                    let elapsed = try await ContinuousClock().measure {
                        _ = try await recognizeObjectsInImage(
                            path: path,
                            imageRecognizer: recognizer,
                            confidenceLimit: 0.3
                        )
                    }
                    return elapsed.milliseconds
                }
                samples.append(ms)
                records.append(
                    (variant: name, image: imageName, iteration: i, ms: ms)
                )
            }

            var row = SingleBenchRow(variant: name)
            fillStats(&row, samples: samples)
            row.progress = "\(index + 1)/\(test_imgs_path.count) \(imageName)"
            bench.log(
                "\(name) [\(index + 1)/\(test_imgs_path.count)] \(imageName): "
                    + "median \(fmt(row.detMedian)) ms, max \(fmt(row.detMax)) ms",
                level: .info
            )
            rows.append(row)
            allSamples += samples
        }

        var summary = SingleBenchRow(variant: name)
        fillStats(&summary, samples: allSamples)
        summary.progress = "ALL"
        rows.append(summary)

        return (rows: rows, samples: records)
    }

    private func attach(samples: [BenchSample]) {
        var csv = "variant,image,iteration,ms\n"
        for s in samples {
            csv += "\(s.variant),\(s.image),\(s.iteration),\(s.ms)\n"
        }
        let att = XCTAttachment(
            uniformTypeIdentifier: "public.comma-separated-values-text",
            name: "benchmark-samples.csv",
            payload: Data(csv.utf8),
            userInfo: nil
        )
        att.lifetime = .keepAlways
        add(att)
    }

    private func fillStats(_ row: inout SingleBenchRow, samples: [Double]) {
        guard !samples.isEmpty else { return }
        let sorted = samples.sorted()
        row.detMin = sorted.first
        row.detMax = sorted.last
        row.detAvg = sorted.reduce(0, +) / Double(sorted.count)
        row.detMedian = percentile(sorted, 0.50)
        row.detP95 = percentile(sorted, 0.95)
    }

    private func percentile(_ sorted: [Double], _ p: Double) -> Double {
        let rank = p * Double(sorted.count - 1)
        let lo = Int(rank.rounded(.down))
        let hi = Int(rank.rounded(.up))
        return sorted[lo] + (sorted[hi] - sorted[lo]) * (rank - Double(lo))
    }

    private func fmt(_ v: Double?) -> String {
        guard let v else { return "   -   " }
        return String(format: "%7.2f", v)
    }

    private func awaitSync<T>(_ work: @escaping () async throws -> T) throws
        -> T
    {
        var result: Result<T, Error>!
        let expt = expectation(description: "work")
        Task {
            do {
                result = .success(try await work())
            } catch {
                result = .failure(error)
            }
            expt.fulfill()
        }
        wait(for: [expt], timeout: 900)
        return try result.get()
    }
}

extension Duration {
    fileprivate var milliseconds: Double {
        let c = components
        return Double(c.seconds) * 1_000 + Double(c.attoseconds) / 1e15
    }
}
