@IsTest
private class HealthIdeasApiCalloutBatchTest {

    private class HealthIdeasMock implements HttpCalloutMock {
        Integer statusCode;
        String statusText;
        String body;

        HealthIdeasMock(Integer statusCode, String statusText, String body) {
            this.statusCode = statusCode;
            this.statusText = statusText;
            this.body = body;
        }

        public HttpResponse respond(HttpRequest req) {
            HttpResponse res = new HttpResponse();
            res.setStatusCode(statusCode);
            res.setStatus(statusText);
            res.setHeader('Content-Type', 'application/json');
            res.setBody(body);
            return res;
        }
    }

    // Looks up the Person Account record type Id for Account.
    private static Id getIndividualRtId() {
        return [
            SELECT Id
            FROM RecordType
            WHERE SObjectType = 'Account'
            AND IsPersonType = true
            LIMIT 1
        ].Id;
    }

    // Creates a reusable test Person Account.
    private static Account createAccount() {
        Id individualRtId = getIndividualRtId();

        Account acc = new Account(
            RecordTypeId = individualRtId,
            FirstName = 'David',
            LastName = 'Scott',
            Type = 'Client',
            Date_of_Birth__pc = Date.newInstance(1996, 11, 14),
            PHN__pc = '9872626777'
        );
        insert acc;
        return acc;
    }

    // Retrieves the batch-level Log__c record for the given root batch job Id.
    private static Log__c getLog(Id rootBatchJobId) {
        return [
            SELECT Status__c, Failed_Chunks__c, Error_Message__c, Stack_Trace__c
            FROM Log__c
            WHERE JobId__c = :String.valueOf(rootBatchJobId)
            AND Running_User__c = :UserInfo.getUserId()
            LIMIT 1
        ];
    }

    // --- Previous tests (commented out): the batch used to make the callout itself, so these
    // --- scenarios are now covered in HealthIdeasCalloutQueueableTest.
    /*
    private static Log__c getSendRequestLog() {
        return [
            SELECT Error_Message__c
            FROM Log__c
            WHERE Method_Name__c = 'sendHealthIdeasRequest'
            ORDER BY CreatedDate DESC
            LIMIT 1
        ];
    }

    @IsTest
    static void testExecuteHttpFailure() {
        Account acc = createAccount();
        LogService.initializeAsyncStatus(acc.Id, 1, 'HealthIdeasApiCalloutBatch', 'execute');
        Test.setMock(HttpCalloutMock.class, new HealthIdeasMock(500, 'Internal Server Error', '{"error":"failure"}'));

        Test.startTest();
        Database.executeBatch(new HealthIdeasApiCalloutBatch(acc.Id, Date.today(), UserInfo.getUserName(), acc.Id), 1);
        Test.stopTest();

        Log__c logRec = getLog(acc.Id);
        System.assertEquals(TPL_Constants.STATUS_FAILED, logRec.Status__c);
        System.assertEquals(1, logRec.Failed_Chunks__c);
        System.assertEquals(Label.TPL_HI_Callout_Failure_Message, logRec.Error_Message__c);

        Log__c detailedLog = getSendRequestLog();
        System.assert(detailedLog.Error_Message__c.contains('Internal Server Error'));
    }

    @IsTest
    static void testExecuteBadJson() {
        Account acc = createAccount();
        LogService.initializeAsyncStatus(acc.Id, 1, 'HealthIdeasApiCalloutBatch', 'execute');
        Test.setMock(HttpCalloutMock.class, new HealthIdeasMock(200, 'OK', '{bad json'));

        Test.startTest();
        Database.executeBatch(new HealthIdeasApiCalloutBatch(acc.Id, Date.today(), UserInfo.getUserName(), acc.Id), 1);
        Test.stopTest();

        Log__c logRec = getLog(acc.Id);
        System.assertEquals(TPL_Constants.STATUS_FAILED, logRec.Status__c);
        System.assertEquals(1, logRec.Failed_Chunks__c);
        System.assert(!String.isBlank(logRec.Stack_Trace__c));
    }
    */

    // The batch no longer calls out itself: it must enqueue HealthIdeasCalloutQueueable (attempt 1).
    // Callout/retry/failure behaviour is covered in HealthIdeasCalloutQueueableTest.
    @IsTest
    static void testExecuteEnqueuesCalloutQueueable() {
        Account acc = createAccount();
        LogService.initializeAsyncStatus(acc.Id, 1, 'HealthIdeasApiCalloutBatch', 'execute');
        Test.setMock(HttpCalloutMock.class, new HealthIdeasMock(200, 'OK', '{"msp":[],"hospitalizations":[],"pharmacare":[]}'));

        Test.startTest();
        Database.executeBatch(new HealthIdeasApiCalloutBatch(acc.Id, Date.today(), UserInfo.getUserName(), acc.Id), 1);
        Test.stopTest();

        System.assertEquals(1, [
            SELECT COUNT() FROM AsyncApexJob
            WHERE ApexClass.Name = 'HealthIdeasCalloutQueueable'
        ]);
    }

    // Covers the batch completing for a valid account with an empty-payload mock: confirms the
    // batch job completes and exactly one Log__c record exists for it.
    @IsTest
    static void testExecuteEmptyPayload() {
        Account acc = createAccount();
        LogService.initializeAsyncStatus(acc.Id, 1, 'HealthIdeasApiCalloutBatch', 'execute');
        Test.setMock(HttpCalloutMock.class, new HealthIdeasMock(200, 'OK', '{"msp":[],"hospitalizations":[],"pharmacare":[]}'));

        Test.startTest();
        Id batchJobId = Database.executeBatch(new HealthIdeasApiCalloutBatch(acc.Id, Date.today(), UserInfo.getUserName(), acc.Id), 1);
        Test.stopTest();

        AsyncApexJob job = [SELECT Status FROM AsyncApexJob WHERE Id = :batchJobId LIMIT 1];
        System.assertNotEquals(null, batchJobId);
        System.assertEquals('Completed', job.Status);
        System.assertEquals(1, [SELECT COUNT() FROM Log__c WHERE JobId__c = :String.valueOf(acc.Id)]);
    }

    private class FakeBatchContext implements Database.BatchableContext {
        public Id getJobId() { return null; }
        public Id getChildJobId() { return null; }
    }

    // Empty scope: the chunk is marked failed with the "no account found" message.
    @IsTest
    static void testExecuteEmptyScope() {
        Id rootId = '001000000000001AAA';
        new HealthIdeasApiCalloutBatch(rootId, Date.today(), UserInfo.getUserName(), rootId)
            .execute(new FakeBatchContext(), new List<Account>());

        Log__c logRec = getLog(rootId);
        System.assertEquals(TPL_Constants.STATUS_FAILED, logRec.Status__c);
        System.assertEquals(TPL_Constants.ERROR_NO_ACCOUNT_FOUND_HEALTH_IDEAS, logRec.Error_Message__c);
    }

    // Unexpected exception inside execute (null asOfDate) is caught and the chunk is marked failed.
    @IsTest
    static void testExecuteExceptionMarksChunkFailed() {
        Id rootId = '001000000000001AAA';
        new HealthIdeasApiCalloutBatch(rootId, null, UserInfo.getUserName(), rootId)
            .execute(new FakeBatchContext(), new List<Account>{ new Account(Id = rootId) });

        System.assertEquals(TPL_Constants.STATUS_FAILED, getLog(rootId).Status__c);
    }
}