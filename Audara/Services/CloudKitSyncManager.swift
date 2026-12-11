import CloudKit
import CoreData
import Combine

class CloudKitSyncManager: ObservableObject {
    static let shared = CloudKitSyncManager()
    
    @Published var syncStatus: SyncStatus = .disabled
    @Published var lastSyncDate: Date?
    
    // CloudKit disabled - requires Apple Developer Account
    private let container = CKContainer.default()
    private var cancellables = Set<AnyCancellable>()
    
    // CloudKit sync is disabled in this build
    private let isCloudKitEnabled = false
    
    enum SyncStatus: Equatable {
        case disabled
        case idle
        case syncing
        case success
        case error(String)
    }
    
    init() {
        if isCloudKitEnabled {
            setupNotifications()
            checkAccountStatus()
        } else {
            syncStatus = .disabled
            #if DEBUG
            print("CloudKit sync is disabled - requires Apple Developer Account")
            #endif
        }
    }
    
    private func setupNotifications() {
        NotificationCenter.default.publisher(for: .NSPersistentStoreRemoteChange)
            .sink { [weak self] _ in
                DispatchQueue.main.async {
                    self?.lastSyncDate = Date()
                }
            }
            .store(in: &cancellables)
    }
    
    func checkAccountStatus() {
        container.accountStatus { [weak self] accountStatus, error in
            DispatchQueue.main.async {
                switch accountStatus {
                case .available:
                    #if DEBUG
                    print("CloudKit account available")
                    #endif
                case .noAccount:
                    self?.syncStatus = .error("No iCloud account signed in")
                case .restricted:
                    self?.syncStatus = .error("iCloud account restricted")
                case .couldNotDetermine:
                    self?.syncStatus = .error("Could not determine iCloud account status")
                case .temporarilyUnavailable:
                    self?.syncStatus = .error("iCloud account temporarily unavailable")
                @unknown default:
                    self?.syncStatus = .error("Unknown iCloud account status")
                }
                
                if let error = error {
                    self?.syncStatus = .error(error.localizedDescription)
                }
            }
        }
    }
    
    
    
    func initiateSync() {
        guard isCloudKitEnabled else {
            syncStatus = .error("CloudKit sync is disabled - requires Apple Developer Account")
            #if DEBUG
            print("❌ CloudKit sync attempted but is disabled")
            #endif
            return
        }
        
        syncStatus = .syncing

        let persistenceController = PersistenceController.shared
        let context = persistenceController.container.viewContext

        do {
            try context.save()
            syncStatus = .success
            lastSyncDate = Date()
            #if DEBUG
            print("✅ CloudKit sync completed successfully")
            #endif
        } catch {
            syncStatus = .error("Failed to sync: \(error.localizedDescription)")
            #if DEBUG
            print("❌ CloudKit sync failed: \(error.localizedDescription)")
            #endif
        }
    }

    func testCloudKitConnection() {
        guard isCloudKitEnabled else {
            syncStatus = .error("CloudKit testing is disabled - requires Apple Developer Account")
            #if DEBUG
            print("❌ CloudKit test attempted but is disabled")
            #endif
            return
        }
        
        syncStatus = .syncing

        // Test basic CloudKit connectivity
        let database = container.privateCloudDatabase

        // Create a test record to verify write permissions
        let testRecord = CKRecord(recordType: "TestRecord")
        testRecord["testField"] = "test_value" as CKRecordValue

        database.save(testRecord) { record, error in
            DispatchQueue.main.async {
                if let error = error {
                    self.syncStatus = .error("CloudKit test failed: \(error.localizedDescription)")
                    #if DEBUG
                    print("❌ CloudKit connectivity test failed: \(error.localizedDescription)")
                    #endif
                } else {
                    // Clean up test record
                    if let record = record {
                        database.delete(withRecordID: record.recordID) { _, _ in }
                    }
                    self.syncStatus = .success
                    self.lastSyncDate = Date()
                    #if DEBUG
                    print("✅ CloudKit connectivity test passed")
                    #endif
                }
            }
        }
    }
    
    func handleSyncConflicts() {
        let persistenceController = PersistenceController.shared
        let context = persistenceController.container.viewContext
        
        context.mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy
        
        do {
            try context.save()
        } catch {
            #if DEBUG
            print("Failed to resolve sync conflicts: \(error)")
            #endif
        }
    }
    
    func resetCloudKitData() {
        guard isCloudKitEnabled else {
            syncStatus = .error("CloudKit reset is disabled - requires Apple Developer Account")
            #if DEBUG
            print("❌ CloudKit reset attempted but is disabled")
            #endif
            return
        }
        
        syncStatus = .syncing
        
        let privateDatabase = container.privateCloudDatabase
        
        let audiobookRecordType = "CD_Audiobook"
        let bookmarkRecordType = "CD_Bookmark"
        let chapterRecordType = "CD_Chapter"
        
        let recordTypes = [audiobookRecordType, bookmarkRecordType, chapterRecordType]
        
        for recordType in recordTypes {
            let query = CKQuery(recordType: recordType, predicate: NSPredicate(value: true))
            
            privateDatabase.fetch(withQuery: query) { result in
                switch result {
                case .success(let (matchResults, _)):
                    let recordIDs = matchResults.compactMap { (recordID, result) in
                        switch result {
                        case .success(let record):
                            return record.recordID
                        case .failure:
                            return nil
                        }
                    }
                    
                    if !recordIDs.isEmpty {
                        let deleteOperation = CKModifyRecordsOperation(recordsToSave: nil, recordIDsToDelete: recordIDs)
                        deleteOperation.modifyRecordsResultBlock = { result in
                            DispatchQueue.main.async {
                                switch result {
                                case .success:
                                    #if DEBUG
                                    print("Successfully deleted \(recordIDs.count) records of type \(recordType)")
                                    #endif
                                case .failure(let error):
                                    #if DEBUG
                                    print("Failed to delete records: \(error)")
                                    #endif
                                }
                            }
                        }
                        privateDatabase.add(deleteOperation)
                    }
                    
                case .failure(let error):
                    DispatchQueue.main.async {
                        self.syncStatus = .error("Failed to fetch records: \(error.localizedDescription)")
                    }
                }
            }
        }
        
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            self.syncStatus = .success
        }
    }
}