import Foundation

extension ICloudBackupStore {
    @MainActor
    final class SyncWaiter {
        let id = UUID()
        var continuation: CheckedContinuation<Void, Never>?
        var granted = false
    }

    enum SyncInterruption: Error {
        case disabled
        case localDataChanged
        case cloudBackupChanged(ICloudBackupSnapshot?)
    }

    func launchAutoSync() {
        let id = UUID()
        autoSyncTasks[id] = Task { [weak self] in
            defer { self?.autoSyncTasks[id] = nil }
            await self?.syncNow()
        }
    }

    func cancelAutomaticSyncs() {
        scheduledSyncTask?.cancel()
        scheduledSyncTask = nil
        let tasks = autoSyncTasks.values
        autoSyncTasks.removeAll()
        for task in tasks {
            task.cancel()
        }
    }

    private func cancelManualWaiter(id: UUID) {
        guard let index = manualWaiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = manualWaiters.remove(at: index)
        let continuation = waiter.continuation
        waiter.continuation = nil
        continuation?.resume()
    }

    func cancelAllManualWaiters() {
        let waiters = manualWaiters
        manualWaiters.removeAll()
        for waiter in waiters {
            let continuation = waiter.continuation
            waiter.continuation = nil
            continuation?.resume()
        }
    }

    private func acquireManualSyncTurn() async -> Bool {
        guard !Task.isCancelled, isEnabled else {
            if !isEnabled { phase = .disabled }
            return false
        }
        if !isSyncing, manualWaiters.isEmpty {
            isSyncing = true
            return true
        }
        let requestGeneration = syncGeneration
        let waiter = SyncWaiter()
        let waiterID = waiter.id
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled, isEnabled, requestGeneration == syncGeneration else {
                    continuation.resume()
                    return
                }
                waiter.continuation = continuation
                manualWaiters.append(waiter)
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelManualWaiter(id: waiterID)
            }
        }
        guard waiter.granted else { return false }
        guard !Task.isCancelled, isEnabled, requestGeneration == syncGeneration else {
            releaseSyncBaton(handOffQueuedSync: isEnabled && needsSync)
            return false
        }
        return true
    }

    private func releaseSyncBaton(handOffQueuedSync: Bool) {
        if isEnabled, !manualWaiters.isEmpty {
            let next = manualWaiters.removeFirst()
            next.granted = true
            let continuation = next.continuation
            next.continuation = nil
            continuation?.resume()
            return
        }
        isSyncing = false
        needsSync = false
        if !isEnabled {
            cancelAllManualWaiters()
            phase = .disabled
            return
        }
        if phase == .syncing {
            phase = .ready
        }
        if handOffQueuedSync {
            // A cancelled task cannot service another caller's request.
            // Reconcile fresh data without replaying a manual backup or restore.
            launchAutoSync()
        }
    }

    func runSync(
        manual: Bool = false,
        retryOnLocalChange: Bool = false,
        _ operation: () async throws -> Void
    ) async {
        guard !Task.isCancelled else { return }
        guard isEnabled else {
            needsSync = false
            phase = .disabled
            return
        }
        if manual {
            // Explicit user backup/restore must supersede pending automatic syncs
            // and wait for any active sync instead of folding into reconcile().
            cancelAutomaticSyncs()
            guard await acquireManualSyncTurn() else { return }
        } else {
            guard !isSyncing, manualWaiters.isEmpty else {
                // Don't drop the request: fold it into a follow-up reconcile
                // once the current attempt finishes.
                needsSync = true
                return
            }
            isSyncing = true
        }

        syncAttempt &+= 1
        phase = .syncing
        var handOffQueuedSync = false
        defer {
            activeSyncGeneration = nil
            syncAttempt &+= 1
            releaseSyncBaton(handOffQueuedSync: handOffQueuedSync)
        }

        func finishCancelled() {
            handOffQueuedSync = needsSync
            phase = isEnabled ? .ready : .disabled
        }

        var firstAttempt = true
        while true {
            guard !Task.isCancelled else {
                finishCancelled()
                return
            }
            needsSync = false
            activeSyncGeneration = syncGeneration
            var completed = false
            let canRetry = retryOnLocalChange || !firstAttempt
            do {
                if firstAttempt {
                    try await operation()
                } else {
                    // A request arrived while the original operation ran.
                    // Reconcile instead of repeating a user-initiated
                    // restore/backup against a newer local state.
                    try await reconcile()
                }
                completed = true
                firstAttempt = false
            } catch SyncInterruption.disabled {
                // The user disabled sync (or toggled it off and on)
                // while this attempt was in flight. Fall through so a
                // re-enable can still pick up pending work.
                firstAttempt = false
            } catch SyncInterruption.localDataChanged {
                if Task.isCancelled {
                    finishCancelled()
                    return
                }
                if isEnabled, activeSyncGeneration == syncGeneration {
                    guard canRetry, manualWaiters.isEmpty else {
                        if !canRetry {
                            setFailure(ICloudBackupError.conflict)
                        }
                        return
                    }
                    firstAttempt = false
                    // A local-change retry belongs to this task, unlike a queued request.
                    continue
                }
                firstAttempt = false
            } catch SyncInterruption.cloudBackupChanged(let current) {
                if Task.isCancelled {
                    finishCancelled()
                    return
                }
                if isEnabled, activeSyncGeneration == syncGeneration {
                    lastBackup = current.map(ICloudBackupSummary.init(snapshot:))
                    setFailure(ICloudBackupError.conflict)
                    return
                }
                firstAttempt = false
            } catch {
                if error.isCancellation || Task.isCancelled {
                    finishCancelled()
                    return
                }
                if isEnabled, activeSyncGeneration == syncGeneration {
                    setFailure(error)
                    return
                }
                firstAttempt = false
            }

            guard isEnabled else {
                phase = .disabled
                return
            }
            if !manualWaiters.isEmpty {
                if completed {
                    phase = .ready
                    lastError = nil
                }
                return
            }
            guard needsSync else {
                phase = .ready
                if completed {
                    lastError = nil
                }
                return
            }
            // Loop again with a fresh generation check.
        }
    }
}
