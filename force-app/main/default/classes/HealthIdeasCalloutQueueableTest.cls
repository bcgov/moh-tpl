/**
 * Purpose:
 * Covers BCMOHAD-32921: HealthIdeasCalloutQueueable (one callout attempt per transaction, self re-enqueue on
 * retryable failures) and the single-attempt mode of HealthIdeasApiIntegration.sendHealthIdeasRequest
 * (attemptNumber != null). The synchronous retry loop (attemptNumber == null) is covered in HealthIdeasApiIntegrationTest.
 */
@IsTest
private class HealthIdeasCalloutQueueableTest {

    private static Integer calloutCount = 0;

    private class HealthIdeasMock implements HttpCalloutMock {
        Integer statusCode;
        String statusText;
        String body;
        Boolean throwTimeout;

        HealthIdeasMock(Integer statusCode, String statusText, String body) {
            this.statusCode = statusCode;
            this.statusText = statusText;
            this.body = body;
            this.throwTimeout = false;
        }

        HealthIdeasMock(Boolean throwTimeout) {
            this.throwTimeout = throwTimeout;
        }

        public HttpResponse respond(HttpRequest req) {
            calloutCount++;
            if (throwTimeout) {
                throw new CalloutException(TPL_Constants.TIMEOUT_ERROR_MESSAGE);
            }
            HttpResponse res = new HttpResponse();
            res.setStatusCode(statusCode);
            res.setStatus(statusText);
            res.setHeader('Content-Type', 'application/json');
            res.setBody(body);
            return res;
        }
    }

    // No DML before the callout (it would cause "uncommitted work pending"): the account is built in memory
    // with a fake Id, and LogService creates the status Log__c on demand after the callout.
    private static Account getAccount() {
        return new Account(Id = '001000000000001AAA', PHN__pc = '9872626777');
    }

    private static Log__c getLog(Id rootBatchJobId) {
        return [
            SELECT Status__c, Failed_Chunks__c, Error_Message__c, Stack_Trace__c
            FROM Log__c
            WHERE JobId__c = :String.valueOf(rootBatchJobId)
            AND Running_User__c = :UserInfo.getUserId()
            LIMIT 1
        ];
    }

    private static Integer integrationErrorLogCount() {
        return [SELECT COUNT() FROM Log__c WHERE Method_Name__c = 'sendHealthIdeasRequest'];
    }

    private static void run(Account acc, Integer attemptNumber) {
        new HealthIdeasCalloutQueueable(
            acc, acc.Id, UserInfo.getUserName(), Date.today(), Date.today(), attemptNumber
        ).execute(null);
    }

    private static HealthIdeasApiIntegration.IntegrationResult send(Integer attemptNumber) {
        return HealthIdeasApiIntegration.sendHealthIdeasRequest(
            UserInfo.getUserName(), getAccount(), Date.today(), Date.today(), attemptNumber
        );
    }

    // ---------------------------------------------------------------------------------------------
    // HealthIdeasCalloutQueueable
    // ---------------------------------------------------------------------------------------------

    // A retryable HTTP failure on a non-final attempt must enqueue the next attempt and not fail the chunk.
    @IsTest
    static void testRetryableStatusEnqueuesNextAttempt() {
        Account acc = getAccount();
        Test.setMock(HttpCalloutMock.class, new HealthIdeasMock(500, 'Internal Server Error', '{}'));

        run(acc, 1);

        System.assertEquals(1, Limits.getQueueableJobs(), 'Next attempt should be enqueued');
        System.assertEquals(0, [SELECT COUNT() FROM Log__c WHERE Status__c = :TPL_Constants.STATUS_FAILED], 'Chunk must not be failed');
    }

    // A read timeout on a non-final attempt must also enqueue the next attempt.
    @IsTest
    static void testTimeoutEnqueuesNextAttempt() {
        Account acc = getAccount();
        Test.setMock(HttpCalloutMock.class, new HealthIdeasMock(true));

        run(acc, 2);

        System.assertEquals(1, Limits.getQueueableJobs(), 'Next attempt should be enqueued');
        System.assertEquals(0, [SELECT COUNT() FROM Log__c WHERE Status__c = :TPL_Constants.STATUS_FAILED], 'Chunk must not be failed');
    }

    // Final attempt with a retryable failure: no more retries, chunk is marked failed and the detail is logged.
    @IsTest
    static void testFinalAttemptFailureMarksChunkFailed() {
        Account acc = getAccount();
        Test.setMock(HttpCalloutMock.class, new HealthIdeasMock(500, 'Internal Server Error', '{"error":"failure"}'));

        run(acc, TPL_Constants.MAX_ATTEMPTS);

        System.assertEquals(0, Limits.getQueueableJobs(), 'No attempt beyond MAX_ATTEMPTS');
        Log__c logRec = getLog(acc.Id);
        System.assertEquals(TPL_Constants.STATUS_FAILED, logRec.Status__c);
        System.assertEquals(1, logRec.Failed_Chunks__c);
        System.assertEquals(Label.TPL_HI_Service_Unavailable_Message, logRec.Error_Message__c);
        System.assertEquals(1, integrationErrorLogCount(), 'Final failure detail must be logged');
    }

    // A non-retryable status (e.g. 400) fails immediately on attempt 1 without retrying.
    @IsTest
    static void testNonRetryableStatusFailsImmediately() {
        Account acc = getAccount();
        Test.setMock(HttpCalloutMock.class, new HealthIdeasMock(400, 'Bad Request', '{}'));

        run(acc, 1);

        System.assertEquals(0, Limits.getQueueableJobs());
        Log__c logRec = getLog(acc.Id);
        System.assertEquals(TPL_Constants.STATUS_FAILED, logRec.Status__c);
        System.assertEquals(Label.TPL_HI_Callout_Failure_Message, logRec.Error_Message__c);
    }

    // HTTP 200 with unparseable JSON fails the chunk with a stack trace.
    @IsTest
    static void testBadJson() {
        Account acc = getAccount();
        Test.setMock(HttpCalloutMock.class, new HealthIdeasMock(200, 'OK', '{bad json'));

        run(acc, 1);

        Log__c logRec = getLog(acc.Id);
        System.assertEquals(TPL_Constants.STATUS_FAILED, logRec.Status__c);
        System.assertEquals(1, logRec.Failed_Chunks__c);
        System.assert(!String.isBlank(logRec.Stack_Trace__c));
    }

    // HTTP 200 with empty payload hands off to the Pharmacare queueable to move the chain forward.
    @IsTest
    static void testEmptyPayloadEnqueuesPharmacareQueueable() {
        Account acc = getAccount();
        Test.setMock(HttpCalloutMock.class, new HealthIdeasMock(200, 'OK', '{"msp":[],"hospitalizations":[],"pharmacare":[]}'));

        run(acc, 1);

        System.assertEquals(1, Limits.getQueueableJobs());
        System.assertEquals(0, [SELECT COUNT() FROM Log__c WHERE Status__c = :TPL_Constants.STATUS_FAILED], 'Chunk must not be failed');
    }

    // ---------------------------------------------------------------------------------------------
    // HealthIdeasApiIntegration.sendHealthIdeasRequest in single-attempt mode (attemptNumber != null)
    // ---------------------------------------------------------------------------------------------

    // Success returns the body, is not retryable and makes exactly one callout.
    @IsTest
    static void testSingleAttempt_Success() {
        calloutCount = 0;
        Test.setMock(HttpCalloutMock.class, new HealthIdeasMock(200, 'OK', '{"msp":[]}'));

        HealthIdeasApiIntegration.IntegrationResult result = send(1);

        System.assertEquals(true, result.success);
        System.assertEquals(false, result.retryable);
        System.assertEquals('{"msp":[]}', result.responseBody);
        System.assertEquals(1, calloutCount);
    }

    // HTTP 500 on a non-final attempt makes ONE callout (no internal loop), is retryable and is not logged.
    @IsTest
    static void testSingleAttempt_Http500_NonFinal_IsRetryableAndNotLogged() {
        calloutCount = 0;
        Test.setMock(HttpCalloutMock.class, new HealthIdeasMock(500, 'Internal Server Error', '{}'));

        HealthIdeasApiIntegration.IntegrationResult result = send(1);

        System.assertEquals(false, result.success);
        System.assertEquals(true, result.retryable);
        System.assertEquals(Label.TPL_HI_Callout_Failure_Message, result.errorMessage);
        System.assertEquals(1, calloutCount, 'Single-attempt mode must not loop');
        System.assertEquals(0, integrationErrorLogCount());
    }

    // HTTP 408 on attempt 2 is retryable as well.
    @IsTest
    static void testSingleAttempt_Http408_Attempt2_IsRetryable() {
        calloutCount = 0;
        Test.setMock(HttpCalloutMock.class, new HealthIdeasMock(408, 'Request Timeout', '{}'));

        HealthIdeasApiIntegration.IntegrationResult result = send(2);

        System.assertEquals(false, result.success);
        System.assertEquals(true, result.retryable);
        System.assertEquals(1, calloutCount);
        System.assertEquals(0, integrationErrorLogCount());
    }

    // HTTP 500 on the final attempt is not retryable and the failure is logged.
    @IsTest
    static void testSingleAttempt_Http500_FinalAttempt_NotRetryableAndLogged() {
        calloutCount = 0;
        Test.setMock(HttpCalloutMock.class, new HealthIdeasMock(500, 'Internal Server Error', '{"error":"failure"}'));

        HealthIdeasApiIntegration.IntegrationResult result = send(TPL_Constants.MAX_ATTEMPTS);

        System.assertEquals(false, result.success);
        System.assertEquals(false, result.retryable);
        System.assertEquals(Label.TPL_HI_Service_Unavailable_Message, result.errorMessage);
        System.assertEquals(1, calloutCount);
        System.assertEquals(1, integrationErrorLogCount());
    }

    // A non-retryable status (400) on attempt 1 fails immediately, is not retryable and is logged.
    @IsTest
    static void testSingleAttempt_Http400_NotRetryableAndLogged() {
        calloutCount = 0;
        Test.setMock(HttpCalloutMock.class, new HealthIdeasMock(400, 'Bad Request', '{}'));

        HealthIdeasApiIntegration.IntegrationResult result = send(1);

        System.assertEquals(false, result.success);
        System.assertEquals(false, result.retryable);
        System.assertEquals(1, calloutCount);
        System.assertEquals(1, integrationErrorLogCount());
    }

    // A read timeout on a non-final attempt is retryable and not logged.
    @IsTest
    static void testSingleAttempt_Timeout_NonFinal_IsRetryableAndNotLogged() {
        calloutCount = 0;
        Test.setMock(HttpCalloutMock.class, new HealthIdeasMock(true));

        HealthIdeasApiIntegration.IntegrationResult result = send(2);

        System.assertEquals(false, result.success);
        System.assertEquals(true, result.retryable);
        System.assertEquals(1, calloutCount, 'Single-attempt mode must not loop');
        System.assertEquals(0, integrationErrorLogCount());
    }

    // A read timeout on the final attempt is not retryable and is logged.
    @IsTest
    static void testSingleAttempt_Timeout_FinalAttempt_NotRetryableAndLogged() {
        calloutCount = 0;
        Test.setMock(HttpCalloutMock.class, new HealthIdeasMock(true));

        HealthIdeasApiIntegration.IntegrationResult result = send(TPL_Constants.MAX_ATTEMPTS);

        System.assertEquals(false, result.success);
        System.assertEquals(false, result.retryable);
        System.assertEquals(1, calloutCount);
        System.assertEquals(1, integrationErrorLogCount());
    }

    // The configured timeout plus the per-attempt increment must be capped at the platform maximum on a late
    // attempt (an uncapped value above 120000 ms would make setTimeout throw and the call would not succeed).
    @IsTest
    static void testSingleAttempt_TimeoutIsCappedAtPlatformMaximum() {
        calloutCount = 0;
        Test.setMock(HttpCalloutMock.class, new HealthIdeasMock(200, 'OK', '{}'));

        HealthIdeasApiIntegration.IntegrationResult result = send(TPL_Constants.MAX_ATTEMPTS);

        System.assertEquals(true, result.success, 'Timeout must stay within the 120s platform maximum');
        System.assertEquals(1, calloutCount);
    }

    // An attemptNumber below 1 is treated as attempt 1 (retryable, not final).
    @IsTest
    static void testSingleAttempt_AttemptNumberBelowOneTreatedAsFirst() {
        calloutCount = 0;
        Test.setMock(HttpCalloutMock.class, new HealthIdeasMock(500, 'Internal Server Error', '{}'));

        HealthIdeasApiIntegration.IntegrationResult result = send(0);

        System.assertEquals(true, result.retryable);
        System.assertEquals(1, calloutCount);
    }
}