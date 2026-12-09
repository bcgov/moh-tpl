/**
 * Author: Nikhil Jeenru
 * Company: CGI
 * Purpose:
 * Handles HealthIdeas API callouts for one configured date chunk.
 * This batch retrieves HealthIdeas data for the selected Account and date range,
 * parses the API response, and starts the MSP queueable chain when payload data exists.
 * The next date chunk is started later by the Pharmacare queueable after the current
 * queueable chain finishes.
 */
public with sharing class HealthIdeasApiCalloutBatch
implements Database.Batchable<SObject>, Database.AllowsCallouts {
    
    private Id accountId;
    private Date asOfDate;
    private String requesterUserName;
    private Id rootBatchJobId;
    
    public HealthIdeasApiCalloutBatch(
        Id accountId,
        Date asOfDate,
        String requesterUserName,
        Id rootBatchJobId
    ) {
        this.accountId = accountId;
        this.asOfDate = asOfDate;
        this.requesterUserName = requesterUserName;
        this.rootBatchJobId = rootBatchJobId;
    }
    
    public Database.QueryLocator start(Database.BatchableContext bc) {
        return Database.getQueryLocator([
            SELECT Id, PHN__pc
            FROM Account
            WHERE Id = :accountId
        ]);
    }
    
    public void execute(Database.BatchableContext bc, List<Account> scope) {
        try {
            if (scope.isEmpty()) {
                LogService.markChunkFailed(
                    rootBatchJobId,
                    bc.getJobId(),
                    TPL_Constants.ERROR_NO_ACCOUNT_FOUND_HEALTH_IDEAS,
                    null,
                    'HealthIdeasApiCalloutBatch',
                    'execute'
                );
                return;
            }
            
            Date currentEndDate =
                HealthIdeasApiIntegration.getHealthIdeasChunkEndDate(asOfDate);            
            // BCMOHAD-32921: the callout (and its retries) now run in HealthIdeasCalloutQueueable, one attempt
            // per transaction, so the retries no longer share this transaction's 120s cumulative callout limit.
            // The payload parsing / MSP-Pharmacare hand-off below moved into that queueable.
            System.enqueueJob(new HealthIdeasCalloutQueueable(
                scope[0],
                rootBatchJobId,
                requesterUserName,
                asOfDate,
                currentEndDate,
                1
            ));
            return;
        }
        catch (Exception e) {
            string stackTrace = e.getStackTraceString();
            LogService.markChunkFailed(
                rootBatchJobId,
                bc.getJobId(),
                e.getMessage(),
                stackTrace,
                'HealthIdeasApiCalloutBatch',
                'execute'
            ); 
        }
    }   
    public void finish(Database.BatchableContext bc) {
        LogService.logExtendedStatus(bc.getJobId(), rootBatchJobId);
    }
}