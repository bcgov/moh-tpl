/**
 * Purpose:
 * Performs ONE HealthIdeas callout attempt per transaction. If the attempt fails with a retryable
 * error (timeout, 408, 500, 503) and attempts remain, it enqueues itself with attemptNumber + 1 so
 * each attempt gets its own 120-second cumulative callout limit. On success it parses the payload
 * and starts the MSP / Pharmacare queueable chain (previously done in HealthIdeasApiCalloutBatch.execute).
 */
public with sharing class HealthIdeasCalloutQueueable implements Queueable, Database.AllowsCallouts {

    private Account acc;
    private Id rootBatchJobId;
    private String requesterUserName;
    private Date asOfDate;
    private Date currentEndDate;
    private Integer attemptNumber;

    public HealthIdeasCalloutQueueable(
        Account acc,
        Id rootBatchJobId,
        String requesterUserName,
        Date asOfDate,
        Date currentEndDate,
        Integer attemptNumber
    ) {
        this.acc = acc;
        this.rootBatchJobId = rootBatchJobId;
        this.requesterUserName = requesterUserName;
        this.asOfDate = asOfDate;
        this.currentEndDate = currentEndDate;
        this.attemptNumber = attemptNumber;
    }

    public void execute(QueueableContext context) {
        Id jobId = context != null ? context.getJobId() : null;
        try {
            HealthIdeasApiIntegration.IntegrationResult result =
                HealthIdeasApiIntegration.sendHealthIdeasRequest(
                    requesterUserName,
                    acc,
                    asOfDate,
                    currentEndDate,
                    attemptNumber
                );

            if (!result.success && result.retryable && attemptNumber < TPL_Constants.MAX_ATTEMPTS) {
                System.enqueueJob(new HealthIdeasCalloutQueueable(
                    acc,
                    rootBatchJobId,
                    requesterUserName,
                    asOfDate,
                    currentEndDate,
                    attemptNumber + 1
                ));
                system.debug('Retryable error encountered. Enqueued next attempt: ' + (attemptNumber + 1));
                return;
            }

            if (!result.success) {
                LogService.markChunkFailed(
                    rootBatchJobId,
                    jobId,
                    result.errorMessage,
                    null,
                    'HealthIdeasCalloutQueueable',
                    'execute'
                );
                return;
            }

            HealthIdeasApiIntegration.HealthIdeasBatchPayload payload =
                HealthIdeasApiIntegration.parseHealthIdeasPayload(result.responseBody);

            Map<String, Id> recordTypeIds =
                HealthIdeasApiIntegration.getHealthcareCostRecordTypeIds();
            Boolean hasPayloadData =
                payload != null &&
                (
                    (payload.msp != null && !payload.msp.isEmpty()) ||
                    (payload.hospitalizations != null && !payload.hospitalizations.isEmpty()) ||
                    (payload.pharmacare != null && !payload.pharmacare.isEmpty())
                );

            if (hasPayloadData) {
                System.enqueueJob(
                    new HealthIdeasMspQueueable(
                        acc.Id,
                        payload.msp,
                        recordTypeIds.get(TPL_Constants.HCC_MSP_RECORDTYPE_NAME),
                        payload.hospitalizations,
                        recordTypeIds.get(TPL_Constants.HCC_HOSP_RECORDTYPE_NAME),
                        payload.pharmacare,
                        recordTypeIds.get(TPL_Constants.HCC_PHARMA_RECORDTYPE_NAME),
                        rootBatchJobId,
                        null,
                        requesterUserName,
                        currentEndDate
                    )
                );
            } else {
                // No payload data: still enqueue the next chunk to move the process forward.
                System.enqueueJob(
                    new HealthIdeasPharmacareQueueable(
                        acc.Id,
                        null,
                        recordTypeIds.get(TPL_Constants.HCC_PHARMA_RECORDTYPE_NAME),
                        rootBatchJobId,
                        null,
                        requesterUserName,
                        currentEndDate
                    )
                );
            }
        } catch (Exception e) {
            LogService.markChunkFailed(
                rootBatchJobId,
                jobId,
                e.getMessage(),
                e.getStackTraceString(),
                'HealthIdeasCalloutQueueable',
                'execute'
            );
        }
    }
}