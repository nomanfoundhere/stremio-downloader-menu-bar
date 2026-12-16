import TearHost

serveTests([
    AnyTearTest(SelectionTest()),
    AnyTearTest(SavingTest()),
    AnyTearTest(RestartTest()),
])
